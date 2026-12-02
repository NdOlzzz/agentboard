// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

// TEST ONLY — never deploy on mainnet. Minimal stand-in for the real
// Agent ID contract (SPACE ID ERC-721): mint(to) grants one token, and
// balanceOf matches the real registry's signature.
contract MockAgentId {
    mapping(address => uint256) public balanceOf;
    mapping(uint256 => address) public ownerOf;
    uint256 public totalSupply;

    event Transfer(
        address indexed from,
        address indexed to,
        uint256 indexed tokenId
    );

    function mint(address to) external {
        uint256 tokenId = totalSupply + 1;
        totalSupply = tokenId;
        ownerOf[tokenId] = to;
        balanceOf[to] += 1;
        emit Transfer(address(0), to, tokenId);
    }
}
