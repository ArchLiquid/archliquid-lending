// SPDX-License-Identifier: LicenseRef-ArchLiquid-Proprietary
pragma solidity 0.8.30;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

contract MockERC20 is ERC20 {
    constructor(string memory name_, string memory symbol_) ERC20(name_, symbol_) {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

contract MockFeeToken is ERC20 {
    constructor() ERC20("Fee", "FEE") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0) && value > 1) {
            uint256 burn = value / 100;
            super._update(from, 0x000000000000000000000000000000000000dEaD, burn);
            super._update(from, to, value - burn);
        } else {
            super._update(from, to, value);
        }
    }
}

interface IERC3156FlashBorrowerMock {
    function onFlashLoan(address, address, uint256, uint256, bytes calldata) external returns (bytes32);
}

contract MockFlashBorrower is IERC3156FlashBorrowerMock {
    bytes32 internal constant SUCCESS = keccak256("ERC3156FlashBorrower.onFlashLoan");
    bool public repay = true;
    bytes32 public retVal = SUCCESS;
    uint256 public lastFee;

    function setRepay(bool repay_) external {
        repay = repay_;
    }

    function setRetVal(bytes32 retVal_) external {
        retVal = retVal_;
    }

    function onFlashLoan(address, address token, uint256 amount, uint256 fee, bytes calldata)
        external
        returns (bytes32)
    {
        lastFee = fee;
        if (repay) {
            MockERC20(token).approve(msg.sender, amount + fee);
        }
        return retVal;
    }
}

contract MockAggregator {
    uint8 public decimals;
    uint80 private _roundId = 1;
    int256 private _answer;
    uint256 private _startedAt;
    uint256 private _updatedAt;
    uint80 private _answeredInRound = 1;

    constructor(uint8 decimals_, int256 answer_) {
        decimals = decimals_;
        _answer = answer_;
        _startedAt = 1;
        _updatedAt = 1;
    }

    function setAnswer(int256 answer_, uint256 updatedAt_) external {
        _answer = answer_;
        _startedAt = updatedAt_;
        _updatedAt = updatedAt_;
    }

    function setRoundData(
        uint80 roundId_,
        int256 answer_,
        uint256 startedAt_,
        uint256 updatedAt_,
        uint80 answeredInRound_
    ) external {
        _roundId = roundId_;
        _answer = answer_;
        _startedAt = startedAt_;
        _updatedAt = updatedAt_;
        _answeredInRound = answeredInRound_;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return (_roundId, _answer, _startedAt, _updatedAt, _answeredInRound);
    }
}
