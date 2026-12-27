// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

import {IPositionManager} from "../src/interfaces/IUniswapV3.sol";

interface V3Manager is IPositionManager {
    struct Mint {
        address token0;
        address token1;
        uint24 fee;
        int24 tickLower;
        int24 tickUpper;
        uint256 amount0Desired;
        uint256 amount1Desired;
        uint256 amount0Min;
        uint256 amount1Min;
        address recipient;
        uint256 deadline;
    }
    function createAndInitializePoolIfNecessary(address, address, uint24, uint160) external payable returns (address);
    function mint(Mint calldata) external payable returns (uint256, uint128, uint256, uint256);
    function approve(address, uint256) external;
}
