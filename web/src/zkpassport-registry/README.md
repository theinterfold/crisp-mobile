# ZKPassportRegistry artifact

`ZKPassportRegistry.json` is the compiled ZKPassport registry the Aztec testnet instance runs since its 2 Dec 2025 upgrade
(class `0x12484de614598379501c857f038824ff9b6c41365f60b7e2bff84ce6f81339a7`, compiled with Aztec 6.1).

Source: `packages/aztec/ts/registry/ZKPassportRegistry.json` of <https://github.com/zkpassport/zkpassport-packages> at commit
`1aa9d007601433e1c0c63d1bde4f260cbae6bd39` (main, 3 Dec 2025), copied unchanged. `@zkpassport/aztec` 0.1.0-beta.x still bundles the previous
artifact (class `0x2980…bb55`) and no release carries this one yet.

`../register.ts` registers this artifact in the PXE only if its class is the registry's current class on the node; after a further
upgrade registration stops with a message naming both classes. Replace the file (and this commit pin) with the artifact of the new
build, or drop it once `@zkpassport/aztec` ships it.
