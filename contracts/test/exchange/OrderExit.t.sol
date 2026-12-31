// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

import {BookFixture} from "./BookFixture.sol";
import {OptionReserve} from "../../src/exchange/OptionReserve.sol";
import {Side, Request, NotFillable, NotAuthorized} from "../../src/exchange/BookTypes.sol";

contract OrderExitTest is BookFixture {
    function testExpiredDemoBatchDoesNotReleaseOrDependOnFundedPrincipal() external {
        OptionReserve v = issue(false, 5);
        uint256 ownerCash = cash.balanceOf(chris);
        uint256[] memory first = new uint256[](16);
        uint256[] memory second = new uint256[](6);
        for (uint256 i; i < 22; ++i) {
            uint256 id = post(chris, request(Side.Bid, false, 5, 1730e6));
            if (i < 16) first[i] = id;
            else second[i - 16] = id;
        }
        Request memory future = request(Side.Bid, true, 3, 2000e6);
        future.deadline = deadline + 1;
        uint256 live = post(chris, future);
        require(book.escrowed() == 196_300_000);
        vm.warp(deadline);
        vm.prank(dan);
        book.cancel(first);
        require(book.escrowed() == 57_900_000);
        vm.prank(dan);
        book.cancel(second);
        require(book.escrowed() == 6e6 && cash.balanceOf(chris) == ownerCash - 6e6);
        require(book.executable(live) && cash.balanceOf(dan) == INITIAL);
        require(v.outstanding() == 400e6 && cash.balanceOf(address(v)) == 400e6);
        require(!v.fixedPrice() && house.lockedQuote() == 400e6);
        vm.expectRevert(NotFillable.selector);
        book.cancel(second);
        vm.expectRevert(NotAuthorized.selector);
        book.cancel(one(live));
    }
}
