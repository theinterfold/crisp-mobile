# ZKPassportRegistry artifact

`ZKPassportRegistry.json` is the compiled ZKPassport registry the Aztec testnet instance runs since its 2 Dec 2025 upgrade
(class `0x12484de614598379501c857f038824ff9b6c41365f60b7e2bff84ce6f81339a7`, compiled with Aztec 6.1).

Source: `packages/aztec/ts/registry/ZKPassportRegistry.json` of <https://github.com/zkpassport/zkpassport-packages> at commit
`1aa9d007601433e1c0c63d1bde4f260cbae6bd39` (main, 3 Dec 2025), copied unchanged. `@zkpassport/aztec` 0.1.0-beta.x still bundles the previous
artifact (class `0x2980…bb55`) and no release carries this one yet.

`../register.ts` registers this artifact in the PXE only if its class is the registry's current class on the node; after a further
upgrade registration stops with a message naming both classes. Replace the file (and this commit pin) with the artifact of the new
build, or drop it once `@zkpassport/aztec` ships it.

## Swapping CrispAztec.json after a deploy

The app refuses any contract class but this artifact's, so every new `CrispAztec` deploy needs this file replaced in the same
rollout: copy the build's `target/crisp_aztec-CrispAztec.json` re-serialised without whitespace (`jq -c .`), update the class and
commit below, and check `getContractClassFromArtifact(artifact)` equals the instance's `currentContractClassId`. Then register and
vote once through the app before announcing.

## CrispAztec.json

The compiled `CrispAztec` of theinterfold/CRISP `main` at commit `12f0f22` (with the audit fixes of PRs #33 and #34),
`extensions/aztec/contracts/target/crisp_aztec-CrispAztec.json`, JSON re-serialised without whitespace. Class
`0x167b53970c14303deabbbc1ebaee6bf271ba44d1aa967574a9953f314a3a7d3d`: the class of the testnet `CrispAztec`
`0x2ce63b84…ba05b` behind the Sepolia board `0x1564dA6aF49A18F0a8E394150d3f4f370F82b084`. Against the previous build (class
`0x23e2…d6ed`) the app-facing functions (`register*`, `cast`) are unchanged; `get_round` returns `census_limit` instead of
`input_limit` and `get_config` adds `allow_mock_documents`. A contract of another class is refused with a message naming both.
