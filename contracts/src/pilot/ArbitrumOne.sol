// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

/// @dev Arbitrum One only. Native Circle USDC, not USDC.e. Re-check the
/// deployments and heartbeat policies against the linked sources in PILOT.md.
library ArbitrumOne {
    uint256 internal constant CHAIN = 42161;
    address internal constant USDC = 0xaf88d065e77c8cC2239327C5EDb3A432268e5831;
    address internal constant WBTC = 0x2f2a2543B76A4166549F7aaB2e75Bef0aefC5B0f;
    address internal constant MANAGER = 0xC36442b4a4522E871399CD717aBDD847Ab11FE88;
    address internal constant FACTORY = 0x1F98431c8aD98523631AE4a59f267346ea31F984;
    uint24 internal constant FEE = 500;
    address internal constant POOL = 0x0E4831319A50228B9e450861297aB92dee15B44F;
    address internal constant BTC_USD = 0x6ce185860a4963106506C203335A2910413708e9;
    address internal constant USDC_USD = 0x50834F3163758fcC1Df9973b6e91f0F0F0434aD3;
    address internal constant WBTC_BTC = 0x0017abAc5b6f291F9164e35B1234CA1D697f9CF4;
    address internal constant SEQUENCER = 0xFdB631F5EE196F0ed6FAa767959853A9F217697D;
}
