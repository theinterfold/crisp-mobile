# ZKPassportRegistry artifact

`ZKPassportRegistry.json` is the compiled ZKPassport registry the Aztec testnet instance runs since its 2 Dec 2025 upgrade
(class `0x12484de614598379501c857f038824ff9b6c41365f60b7e2bff84ce6f81339a7`, compiled with Aztec 6.1).

Source: `packages/aztec/ts/registry/ZKPassportRegistry.json` of <https://github.com/zkpassport/zkpassport-packages> at commit
`1aa9d007601433e1c0c63d1bde4f260cbae6bd39` (main, 3 Dec 2025), copied unchanged. `@zkpassport/aztec` 0.1.0-beta.x still bundles the previous
artifact (class `0x2980…bb55`) and no release carries this one yet.

`../register.ts` registers this artifact in the PXE only if its class is the registry's current class on the node; after a further
upgrade registration stops with a message naming both classes. Replace the file (and this commit pin) with the artifact of the new
build, or drop it once `@zkpassport/aztec` ships it.

## CrispAztec.json

The compiled `CrispAztec` of CRISP PR #27 (theinterfold/CRISP, branch `fix/aztec-zkpassport-chain-bind`, commit
`3c0ebae2251dd7551913a09f4ffd23266ef3fda6`, `extensions/aztec/contracts/target/crisp_aztec-CrispAztec.json`, JSON re-serialised without
whitespace). Class `0x23e20511106fb014dcb6021aea6358a6a1f1a43617cb6ff7b6b77dbe0471d6ed`: the class of the contract the Sepolia board
`0x9F2b02cacCC113F330d9803a118BD2E46F62BfA0` points to (`0x2381…9eab`). Its functions have the same selectors as the artifact
`@crisp-e3/aztec` 0.29.0 bundles; it verifies registrations with the chain-binding ZKPassport verifier.
