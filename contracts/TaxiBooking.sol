// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/**
 * @title  UrbanMove Taxi Booking & Fare Escrow
 * @author Ikramullah Mazhar - CCT College Dublin, Distributed Digital Transactions CA2
 * @notice Prototype smart contract for UrbanMove Taxi Services (Ireland).
 *         - UrbanMove (the operator) verifies drivers before they can take rides.
 *         - A passenger books a ride and the fare is locked in the contract (escrow).
 *         - A verified driver accepts and starts the ride.
 *         - The passenger confirms arrival and the fare is released to the driver,
 *           minus a small platform fee for UrbanMove.
 *         - Cancellations before the trip starts refund the passenger in full.
 *         - If a passenger never confirms arrival, the driver can claim the fare
 *           once the confirmation window has passed.
 *         - Passengers can rate the driver once per completed ride.
 * @dev    Privacy by design (GDPR Art. 5(1)(c) data minimisation & Art. 25):
 *         no names, licence numbers or addresses are stored on-chain. Only
 *         keccak256 hashes are recorded; the readable data stays in UrbanMove's
 *         off-chain database, where it can be corrected or erased.
 *         Payments use the "pull" pattern (withdraw) to avoid re-entrancy attacks.
 */
contract TaxiBooking {

    // ------------------------------------------------------------------
    //  Data types
    // ------------------------------------------------------------------

    enum RideStatus { Requested, Accepted, InProgress, Completed, Cancelled }

    struct Driver {
        bytes32 licenceHash;      // hash of the driver's SPSV licence number
        bool    registered;
        bool    verified;         // set by UrbanMove after checking the licence
        uint256 ridesCompleted;
        uint256 ratingTotal;
        uint256 ratingCount;
    }

    struct Ride {
        address    passenger;
        address    driver;
        uint256    fare;          // amount held in escrow (wei)
        bytes32    journeyHash;   // hash of pickup + drop-off + secret salt
        RideStatus status;
        uint256    bookedAt;
        uint256    startedAt;
        bool       rated;
    }

    // ------------------------------------------------------------------
    //  State
    // ------------------------------------------------------------------

    address public immutable operator;            // UrbanMove Taxi Services
    uint256 public immutable platformFeePercent;  // e.g. 10 = 10 %
    uint256 public immutable confirmationWindow;  // seconds a passenger has to confirm arrival

    uint256 public rideCount;

    mapping(address => Driver)  public drivers;
    mapping(uint256 => Ride)    public rides;
    mapping(address => uint256) public pendingWithdrawals;

    // ------------------------------------------------------------------
    //  Events (permanent, public audit trail of every action)
    // ------------------------------------------------------------------

    event DriverRegistered(address indexed driver, bytes32 licenceHash);
    event DriverVerified(address indexed driver);
    event DriverSuspended(address indexed driver);
    event RideBooked(uint256 indexed rideId, address indexed passenger, uint256 fare, bytes32 journeyHash);
    event RideAccepted(uint256 indexed rideId, address indexed driver);
    event RideStarted(uint256 indexed rideId, uint256 startedAt);
    event RideCompleted(uint256 indexed rideId, address indexed driver, uint256 driverAmount, uint256 platformFee);
    event RideCancelled(uint256 indexed rideId, address indexed cancelledBy, uint256 refund);
    event FareClaimedAfterTimeout(uint256 indexed rideId, address indexed driver);
    event DriverRated(uint256 indexed rideId, address indexed driver, uint8 stars);
    event Withdrawal(address indexed account, uint256 amount);

    // ------------------------------------------------------------------
    //  Access control
    // ------------------------------------------------------------------

    modifier onlyOperator() {
        require(msg.sender == operator, "Only UrbanMove can do this");
        _;
    }

    modifier rideExists(uint256 rideId) {
        require(rideId > 0 && rideId <= rideCount, "Ride does not exist");
        _;
    }

    /**
     * @param feePercent            UrbanMove's commission on each fare (max 20).
     * @param confirmationSeconds   How long a passenger has to confirm arrival
     *                              before the driver may claim the fare.
     *                              Use 60 for a quick demo, 86400 (24h) in production.
     */
    constructor(uint256 feePercent, uint256 confirmationSeconds) {
        require(feePercent <= 20, "Fee cannot exceed 20%");
        require(confirmationSeconds > 0, "Window must be above zero");
        operator = msg.sender;
        platformFeePercent = feePercent;
        confirmationWindow = confirmationSeconds;
    }

    // ------------------------------------------------------------------
    //  Privacy helper
    // ------------------------------------------------------------------

    /**
     * @notice Turns private text (a licence number, or "pickup|dropoff|salt")
     *         into a hash. This is a free read-only call: nothing is saved
     *         on-chain, only the resulting hash is later passed to the contract.
     */
    function hashPrivateData(string calldata data) external pure returns (bytes32) {
        return keccak256(abi.encodePacked(data));
    }

    // ------------------------------------------------------------------
    //  Driver management
    // ------------------------------------------------------------------

    function registerDriver(bytes32 licenceHash) external {
        require(!drivers[msg.sender].registered, "Driver already registered");
        require(licenceHash != bytes32(0), "Licence hash required");
        require(msg.sender != operator, "Operator cannot be a driver");

        drivers[msg.sender].licenceHash = licenceHash;
        drivers[msg.sender].registered = true;
        emit DriverRegistered(msg.sender, licenceHash);
    }

    function verifyDriver(address driver) external onlyOperator {
        require(drivers[driver].registered, "Driver not registered");
        require(!drivers[driver].verified, "Driver already verified");
        drivers[driver].verified = true;
        emit DriverVerified(driver);
    }

    function suspendDriver(address driver) external onlyOperator {
        require(drivers[driver].verified, "Driver is not active");
        drivers[driver].verified = false;
        emit DriverSuspended(driver);
    }

    // ------------------------------------------------------------------
    //  Ride lifecycle
    // ------------------------------------------------------------------

    /// @notice Passenger books a ride; the ETH sent is locked as the fare.
    function bookRide(bytes32 journeyHash) external payable returns (uint256 rideId) {
        require(msg.value > 0, "Fare must be greater than zero");
        require(journeyHash != bytes32(0), "Journey hash required");

        rideId = ++rideCount;
        Ride storage r = rides[rideId];
        r.passenger   = msg.sender;
        r.fare        = msg.value;
        r.journeyHash = journeyHash;
        r.status      = RideStatus.Requested;
        r.bookedAt    = block.timestamp;

        emit RideBooked(rideId, msg.sender, msg.value, journeyHash);
    }

    /// @notice A verified driver accepts an open booking.
    function acceptRide(uint256 rideId) external rideExists(rideId) {
        Ride storage r = rides[rideId];
        require(drivers[msg.sender].verified, "Only verified drivers can accept rides");
        require(r.status == RideStatus.Requested, "Ride is not open");
        require(msg.sender != r.passenger, "Passenger cannot drive own ride");

        r.driver = msg.sender;
        r.status = RideStatus.Accepted;
        emit RideAccepted(rideId, msg.sender);
    }

    /// @notice The assigned driver picks the passenger up and starts the trip.
    function startRide(uint256 rideId) external rideExists(rideId) {
        Ride storage r = rides[rideId];
        require(msg.sender == r.driver, "Only the assigned driver can start");
        require(r.status == RideStatus.Accepted, "Ride must be accepted first");

        r.status    = RideStatus.InProgress;
        r.startedAt = block.timestamp;
        emit RideStarted(rideId, block.timestamp);
    }

    /// @notice Passenger confirms safe arrival; the fare is released.
    function confirmArrival(uint256 rideId) external rideExists(rideId) {
        Ride storage r = rides[rideId];
        require(msg.sender == r.passenger, "Only the passenger can confirm arrival");
        require(r.status == RideStatus.InProgress, "Ride is not in progress");
        _releaseFare(rideId);
    }

    /// @notice Safety net for drivers if a passenger never confirms arrival.
    function claimFareAfterTimeout(uint256 rideId) external rideExists(rideId) {
        Ride storage r = rides[rideId];
        require(msg.sender == r.driver, "Only the assigned driver can claim");
        require(r.status == RideStatus.InProgress, "Ride is not in progress");
        require(block.timestamp >= r.startedAt + confirmationWindow, "Confirmation window still open");
        emit FareClaimedAfterTimeout(rideId, msg.sender);
        _releaseFare(rideId);
    }

    /**
     * @notice Cancel before the trip starts. The passenger can cancel while the
     *         ride is Requested or Accepted; the assigned driver can cancel while
     *         Accepted. The passenger is always refunded in full.
     */
    function cancelRide(uint256 rideId) external rideExists(rideId) {
        Ride storage r = rides[rideId];
        require(
            r.status == RideStatus.Requested || r.status == RideStatus.Accepted,
            "Ride can no longer be cancelled"
        );
        bool isPassenger = msg.sender == r.passenger;
        bool isDriver    = msg.sender == r.driver && r.status == RideStatus.Accepted;
        require(isPassenger || isDriver, "Not allowed to cancel this ride");

        r.status = RideStatus.Cancelled;
        uint256 refund = r.fare;
        pendingWithdrawals[r.passenger] += refund;
        emit RideCancelled(rideId, msg.sender, refund);
    }

    /// @notice Passenger rates the driver (1-5 stars) once per completed ride.
    function rateDriver(uint256 rideId, uint8 stars) external rideExists(rideId) {
        Ride storage r = rides[rideId];
        require(msg.sender == r.passenger, "Only the passenger can rate");
        require(r.status == RideStatus.Completed, "Ride not completed");
        require(!r.rated, "Ride already rated");
        require(stars >= 1 && stars <= 5, "Rating must be 1 to 5");

        r.rated = true;
        drivers[r.driver].ratingTotal += stars;
        drivers[r.driver].ratingCount += 1;
        emit DriverRated(rideId, r.driver, stars);
    }

    // ------------------------------------------------------------------
    //  Payments (pull pattern)
    // ------------------------------------------------------------------

    /// @notice Withdraw any money owed to you (driver earnings, refunds, fees).
    function withdraw() external {
        uint256 amount = pendingWithdrawals[msg.sender];
        require(amount > 0, "Nothing to withdraw");

        pendingWithdrawals[msg.sender] = 0;            // effects before interaction
        (bool sent, ) = payable(msg.sender).call{value: amount}("");
        require(sent, "Transfer failed");
        emit Withdrawal(msg.sender, amount);
    }

    // ------------------------------------------------------------------
    //  Views
    // ------------------------------------------------------------------

    /// @return Average rating x100 (e.g. 450 = 4.50 stars); 0 if unrated.
    function averageRating(address driver) external view returns (uint256) {
        Driver storage d = drivers[driver];
        if (d.ratingCount == 0) return 0;
        return (d.ratingTotal * 100) / d.ratingCount;
    }

    function getRideStatus(uint256 rideId) external view rideExists(rideId) returns (string memory) {
        RideStatus s = rides[rideId].status;
        if (s == RideStatus.Requested)  return "Requested";
        if (s == RideStatus.Accepted)   return "Accepted";
        if (s == RideStatus.InProgress) return "InProgress";
        if (s == RideStatus.Completed)  return "Completed";
        return "Cancelled";
    }

    function contractBalance() external view returns (uint256) {
        return address(this).balance;
    }

    // ------------------------------------------------------------------
    //  Internal
    // ------------------------------------------------------------------

    function _releaseFare(uint256 rideId) private {
        Ride storage r = rides[rideId];
        r.status = RideStatus.Completed;

        uint256 fee          = (r.fare * platformFeePercent) / 100;
        uint256 driverAmount = r.fare - fee;

        pendingWithdrawals[r.driver] += driverAmount;
        pendingWithdrawals[operator] += fee;
        drivers[r.driver].ridesCompleted += 1;

        emit RideCompleted(rideId, r.driver, driverAmount, fee);
    }
}
