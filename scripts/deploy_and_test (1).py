"""
UrbanMove Taxi Services - deploy & test script (DDT CA2)
Author: Ikramullah Mazhar

Deploys contracts/TaxiBooking.sol to a local Ganache blockchain and runs
every success and failure scenario, printing a PASS/FAIL report.

Requirements:
    pip install web3 py-solc-x
Usage:
    1. Open Ganache (Quickstart). It runs on http://127.0.0.1:7545 by default.
    2. From the repo folder run:  python scripts/deploy_and_test.py
       (or pass another URL:      python scripts/deploy_and_test.py http://127.0.0.1:8545)
"""

import json
import sys
from pathlib import Path

from web3 import Web3
from web3.exceptions import ContractLogicError

ROOT = Path(__file__).resolve().parent.parent
CONTRACT_FILE = ROOT / "contracts" / "TaxiBooking.sol"
BUILD_FILE = ROOT / "build" / "TaxiBooking.json"
SOLC_VERSION = "0.8.20"

GANACHE_URL = sys.argv[1] if len(sys.argv) > 1 else "http://127.0.0.1:7545"
FEE_PERCENT = 10           # UrbanMove takes 10 % of each fare
CONFIRM_WINDOW = 60        # seconds before a driver may claim an unconfirmed fare

results = []


# ----------------------------------------------------------------------
#  Helpers
# ----------------------------------------------------------------------

def compile_contract():
    """Compile with py-solc-x; fall back to the saved build/ artifact."""
    try:
        import solcx
        if SOLC_VERSION not in [str(v) for v in solcx.get_installed_solc_versions()]:
            solcx.install_solc(SOLC_VERSION)
        out = solcx.compile_standard({
            "language": "Solidity",
            "sources": {"TaxiBooking.sol": {"content": CONTRACT_FILE.read_text()}},
            "settings": {
                "evmVersion": "paris",
                "optimizer": {"enabled": True, "runs": 200},
                "outputSelection": {"*": {"*": ["abi", "evm.bytecode.object"]}},
            },
        }, solc_version=SOLC_VERSION)
        c = out["contracts"]["TaxiBooking.sol"]["TaxiBooking"]
        print(f"Compiled with solc {SOLC_VERSION}")
        return c["abi"], "0x" + c["evm"]["bytecode"]["object"]
    except Exception as err:  # no internet / solcx missing
        print(f"solcx unavailable ({type(err).__name__}); using {BUILD_FILE.name}")
        data = json.loads(BUILD_FILE.read_text())
        return data["abi"], data["bytecode"]


def record(name, passed, detail=""):
    results.append((name, passed, detail))
    print(f"[{'PASS' if passed else 'FAIL'}] {name}" + (f"  ->  {detail}" if detail else ""))


def expect_success(name, fn, sender, value=0):
    """Send a transaction that should succeed; return its receipt."""
    try:
        tx = fn.transact({"from": sender, "value": value})
        receipt = w3.eth.wait_for_transaction_receipt(tx)
        record(name, receipt.status == 1, f"gas used {receipt.gasUsed}")
        return receipt
    except Exception as err:
        record(name, False, str(err))
        return None


def expect_revert(name, fn, sender, expected_reason, value=0):
    """Send a transaction that should be rejected with a specific reason."""
    try:
        fn.transact({"from": sender, "value": value})
        record(name, False, "transaction was NOT rejected")
    except ContractLogicError as err:
        msg = str(err)
        record(name, expected_reason in msg, f'reverted: "{expected_reason}"')


def eth(amount):
    return w3.to_wei(amount, "ether")


def show(wei):
    return f"{w3.from_wei(wei, 'ether')} ETH"


# ----------------------------------------------------------------------
#  Setup
# ----------------------------------------------------------------------

w3 = Web3(Web3.HTTPProvider(GANACHE_URL))
if not w3.is_connected():
    sys.exit(f"Cannot reach Ganache at {GANACHE_URL}. Is it running?")

operator, driver, passenger, new_driver, stranger = w3.eth.accounts[:5]
print(f"Connected to {GANACHE_URL} (chain id {w3.eth.chain_id})")
print(f"Operator (UrbanMove): {operator}\nDriver: {driver}\nPassenger: {passenger}\n")

abi, bytecode = compile_contract()
Factory = w3.eth.contract(abi=abi, bytecode=bytecode)

print("\n=== 1. Deployment ===")
expect_revert("Deploy rejected when fee is above 20%",
              Factory.constructor(25, CONFIRM_WINDOW), operator, "Fee cannot exceed 20%")
tx = Factory.constructor(FEE_PERCENT, CONFIRM_WINDOW).transact({"from": operator})
address = w3.eth.wait_for_transaction_receipt(tx).contractAddress
taxi = w3.eth.contract(address=address, abi=abi)
record("Contract deployed", True, address)

f = taxi.functions

# ----------------------------------------------------------------------
#  2. Driver onboarding & verification
# ----------------------------------------------------------------------
print("\n=== 2. Driver verification ===")
licence_hash = f.hashPrivateData("SPSV-LICENCE-D12345").call()
record("Licence number hashed off-chain", licence_hash == Web3.keccak(text="SPSV-LICENCE-D12345"),
       "0x" + licence_hash.hex()[:16] + "...")

expect_success("Driver registers with licence hash", f.registerDriver(licence_hash), driver)
expect_revert("Driver cannot register twice", f.registerDriver(licence_hash), driver,
              "Driver already registered")
expect_revert("Operator cannot register as a driver", f.registerDriver(licence_hash), operator,
              "Operator cannot be a driver")
expect_revert("Only UrbanMove can verify drivers", f.verifyDriver(driver), stranger,
              "Only UrbanMove can do this")
expect_success("UrbanMove verifies the driver", f.verifyDriver(driver), operator)

# ----------------------------------------------------------------------
#  3. Happy path: book -> accept -> start -> confirm -> rate -> withdraw
# ----------------------------------------------------------------------
print("\n=== 3. Full journey (happy path) ===")
journey_hash = f.hashPrivateData("Trinity College Dublin|Dublin Airport|salt-7f3a").call()
fare = eth(0.05)

expect_revert("Booking with zero fare rejected", f.bookRide(journey_hash), passenger,
              "Fare must be greater than zero")
expect_success("Passenger books ride #1 (0.05 ETH in escrow)", f.bookRide(journey_hash), passenger, fare)
record("Contract now holds the fare", f.contractBalance().call() == fare, show(f.contractBalance().call()))

f.registerDriver(f.hashPrivateData("SPSV-LICENCE-D99999").call()).transact({"from": new_driver})
expect_revert("Unverified driver cannot accept", f.acceptRide(1), new_driver,
              "Only verified drivers can accept rides")
expect_revert("Driver cannot start before accepting", f.startRide(1), driver,
              "Only the assigned driver can start")
expect_success("Verified driver accepts ride #1", f.acceptRide(1), driver)
expect_revert("Ride cannot be accepted twice", f.acceptRide(1), driver, "Ride is not open")
expect_revert("Stranger cannot start the ride", f.startRide(1), stranger,
              "Only the assigned driver can start")
expect_success("Driver starts ride #1", f.startRide(1), driver)
expect_revert("Ride in progress cannot be cancelled", f.cancelRide(1), passenger,
              "Ride can no longer be cancelled")
expect_revert("Driver cannot claim fare early", f.claimFareAfterTimeout(1), driver,
              "Confirmation window still open")
expect_revert("Cannot rate before completion", f.rateDriver(1, 5), passenger, "Ride not completed")
expect_revert("Only passenger can confirm arrival", f.confirmArrival(1), driver,
              "Only the passenger can confirm arrival")
expect_success("Passenger confirms arrival -> fare released", f.confirmArrival(1), passenger)
record("Ride #1 status", f.getRideStatus(1).call() == "Completed", f.getRideStatus(1).call())

driver_owed = f.pendingWithdrawals(driver).call()
fee_owed = f.pendingWithdrawals(operator).call()
record("Driver credited 90% of fare", driver_owed == eth(0.045), show(driver_owed))
record("UrbanMove credited 10% fee", fee_owed == eth(0.005), show(fee_owed))

expect_revert("Rating above 5 rejected", f.rateDriver(1, 6), passenger, "Rating must be 1 to 5")
expect_revert("Only passenger can rate", f.rateDriver(1, 5), stranger, "Only the passenger can rate")
expect_success("Passenger rates driver 5 stars", f.rateDriver(1, 5), passenger)
expect_revert("Ride cannot be rated twice", f.rateDriver(1, 4), passenger, "Ride already rated")
record("Driver average rating", f.averageRating(driver).call() == 500,
       f"{f.averageRating(driver).call() / 100:.2f} stars")

before = w3.eth.get_balance(driver)
receipt = expect_success("Driver withdraws earnings", f.withdraw(), driver)
gas_cost = receipt.gasUsed * receipt.effectiveGasPrice if receipt else 0
record("Driver wallet received 0.045 ETH", w3.eth.get_balance(driver) + gas_cost - before == eth(0.045))
expect_revert("Second withdrawal rejected", f.withdraw(), driver, "Nothing to withdraw")
expect_success("UrbanMove withdraws platform fee", f.withdraw(), operator)

# ----------------------------------------------------------------------
#  4. Cancellations & refunds
# ----------------------------------------------------------------------
print("\n=== 4. Cancellations & refunds ===")
expect_success("Passenger books ride #2", f.bookRide(journey_hash), passenger, fare)
expect_revert("Stranger cannot cancel ride #2", f.cancelRide(2), stranger,
              "Not allowed to cancel this ride")
expect_success("Passenger cancels ride #2 before acceptance", f.cancelRide(2), passenger)
record("Passenger refunded in full", f.pendingWithdrawals(passenger).call() == fare,
       show(f.pendingWithdrawals(passenger).call()))
expect_revert("Cancelled ride cannot be accepted", f.acceptRide(2), driver, "Ride is not open")

expect_success("Passenger books ride #3", f.bookRide(journey_hash), passenger, fare)
expect_success("Driver accepts ride #3", f.acceptRide(3), driver)
expect_success("Driver cancels ride #3 after accepting", f.cancelRide(3), driver)
record("Passenger refunded for both rides", f.pendingWithdrawals(passenger).call() == 2 * fare,
       show(f.pendingWithdrawals(passenger).call()))
expect_success("Passenger withdraws refunds", f.withdraw(), passenger)

# ----------------------------------------------------------------------
#  5. Passenger never confirms -> driver claims after timeout
# ----------------------------------------------------------------------
print("\n=== 5. Timeout claim ===")
expect_success("Passenger books ride #4", f.bookRide(journey_hash), passenger, fare)
expect_success("Driver accepts ride #4", f.acceptRide(4), driver)
expect_success("Driver starts ride #4", f.startRide(4), driver)
w3.provider.make_request("evm_increaseTime", [CONFIRM_WINDOW + 1])   # fast-forward time
w3.provider.make_request("evm_mine", [])
expect_success("Driver claims fare after window passes", f.claimFareAfterTimeout(4), driver)
record("Ride #4 status", f.getRideStatus(4).call() == "Completed", f.getRideStatus(4).call())

# ----------------------------------------------------------------------
#  6. Suspension & edge cases
# ----------------------------------------------------------------------
print("\n=== 6. Suspension & edge cases ===")
expect_success("Passenger books ride #5", f.bookRide(journey_hash), passenger, fare)
expect_success("UrbanMove suspends the driver", f.suspendDriver(driver), operator)
expect_revert("Suspended driver cannot accept", f.acceptRide(5), driver,
              "Only verified drivers can accept rides")
expect_revert("Unknown ride ID rejected", f.acceptRide(99), driver, "Ride does not exist")

# A verified driver who books a ride must not be able to accept it themselves
f.verifyDriver(new_driver).transact({"from": operator})
f.bookRide(journey_hash).transact({"from": new_driver, "value": fare})
expect_revert("Driver cannot accept their own booking", f.acceptRide(6), new_driver,
              "Passenger cannot drive own ride")

# ----------------------------------------------------------------------
#  Summary
# ----------------------------------------------------------------------
passed = sum(1 for _, ok, _ in results if ok)
print(f"\n{passed}/{len(results)} checks passed")
sys.exit(0 if passed == len(results) else 1)
