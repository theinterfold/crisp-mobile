import { registerZKPassportRegistry } from '@zkpassport/aztec'
import { registrationSubproofs } from '@crisp-e3/aztec'
import { CrispAztec, registrationCapsule, type CompressedProofResult } from '@crisp-e3/aztec/passport'
import type { Address } from 'viem'

/*
 * `CrispAztec.register` registers the ZKPassport registry in the PXE with the artifact `@zkpassport/aztec` bundles, which is the
 * one from before the registry's 2 Dec upgrade, and refuses the deployed instance (its class changed). This client does what
 * `register` does with the artifact of the deployed build (`./zkpassport-registry`), which `registerZKPassportRegistry` accepts only when its
 * class is the registry's current class on the node. Drop it when `@zkpassport/aztec` ships that artifact.
 */
class DeployedRegistryClient extends CrispAztec {
  async registerWithDeployedRegistry(args: { e3Id: bigint; slot: Address; proof: CompressedProofResult }) {
    const round = await this.getRound(args.e3Id)
    if (!round) throw new Error(`Round ${args.e3Id} is not open on Aztec yet`)
    const { zkpassport_registry } = await this.view<{ zkpassport_registry: Parameters<typeof registerZKPassportRegistry>[2] }>(
      this.contract.methods.get_config(),
    )
    const [{ loadContractArtifact }, { default: json }] = await Promise.all([
      import('@aztec-labs/aztec.js/abi'),
      import('./zkpassport-registry/ZKPassportRegistry.json'),
    ])
    await registerZKPassportRegistry(this.session.wallet, this.session.node, zkpassport_registry, loadContractArtifact(json as never))

    const roundId = this.roundIdFor(args.e3Id)
    const slot = BigInt(args.slot)
    const withAge = round.minAge > 0n
    const withNationality = round.nationalityMode !== 0
    const capsule = await registrationCapsule(this.contract.address, this.session.address, args.proof, registrationSubproofs(round))
    const methods = this.contract.methods
    const call =
      withAge && withNationality
        ? methods.register_with_age_and_nationality(roundId, slot)
        : withAge
          ? methods.register_with_age(roundId, slot)
          : withNationality
            ? methods.register_with_nationality(roundId, slot)
            : methods.register(roundId, slot)
    return this.send(call, [capsule])
  }
}

/** Registers `slot` for the round, like `client.register`, against the registry's deployed build. */
export function registerWithZkPassport(client: CrispAztec, args: { e3Id: bigint; slot: Address; proof: CompressedProofResult }) {
  return new DeployedRegistryClient(client.session, client.contract, client.interfold).registerWithDeployedRegistry(args)
}
