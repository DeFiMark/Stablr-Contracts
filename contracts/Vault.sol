//SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

contract Vault {

    event StrategyAdded(address indexed strategy);
    event StrategyRemoved(address indexed strategy);
    event ReferrerSet(address indexed depositor, address indexed referrer);
    event OwnerSet(address indexed owner);

    address[] public strategies;
    mapping ( address => bool ) public isStrategy;

    mapping ( address => address ) public referredBy;

    address public owner;

    constructor() {
        owner = msg.sender;
    }

    modifier onlyOwner() {
        require(msg.sender == owner, "Only owner can call this function");
        _;
    }

    modifier onlyStrategy() {
        require(isStrategy[msg.sender], "Strategy not added");
        _;
    }

    function setReferralInfo(address depositor, address referrer) external onlyStrategy {
        if (referrer == address(0) || depositor == address(0) || referrer == depositor) {
            return;
        }

        if (referredBy[depositor] == address(0)) {
            referredBy[depositor] = referrer;
            emit ReferrerSet(depositor, referrer);
        }
    }

    function setOwner(address _owner) external onlyOwner {
        owner = _owner;
        emit OwnerSet(_owner);
    }

    function addStrategy(address _strategy) external onlyOwner {
        require(!isStrategy[_strategy], "Strategy already added");
        isStrategy[_strategy] = true;
        strategies.push(_strategy);
        emit StrategyAdded(_strategy);
    }

    function removeStrategy(address _strategy) external onlyOwner {
        require(isStrategy[_strategy], "Strategy not added");
        isStrategy[_strategy] = false;
        for (uint256 i = 0; i < strategies.length; i++) {
            if (strategies[i] == _strategy) {
                strategies[i] = strategies[strategies.length - 1];
                strategies.pop();
                emit StrategyRemoved(_strategy);
                break;
            }
        }
    }
}