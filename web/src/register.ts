import { registerZKPassportRegistry } from '@zkpassport/aztec'
import { registrationSubproofs } from '@crisp-e3/aztec'
import { CrispAztec, registrationCapsule, type CompressedProofResult } from '@crisp-e3/aztec/passport'
import type { AztecSession } from '@crisp-e3/aztec'
import { loadContractArtifact } from '@aztec-labs/aztec.js/abi'
import { AztecAddress } from '@aztec-labs/aztec.js/addresses'
import { Contract } from '@aztec-labs/aztec.js/contracts'
import { getContractClassFromArtifact } from '@aztec-labs/stdlib/contract'
import type { Capsule } from '@aztec-labs/stdlib/tx'
import { getAddress, type Address } from 'viem'
import { mark } from './trace'

/*
 * The deployed `CrispAztec` and ZKPassport registry were built after `@crisp-e3/aztec` 0.29.0 and `@zkpassport/aztec` 0.1.0-beta shipped, and
 * differ from what those packages bundle:
 *   - the registry was upgraded on 2 Dec 2025 (artifact `./zkpassport-registry/ZKPassportRegistry.json`);
 *   - `CrispAztec` verifies registrations with the ZKPassport verifier that binds the chain, whose proof capsule ends with the circuits
 *     version (`registrationCapsule` of `@crisp-e3/aztec/passport` appends it), and its class is the one of `./zkpassport-registry/CrispAztec.json`
 *     (CRISP PR #27, branch fix/aztec-zkpassport-chain-bind, commit 3c0ebae). Its functions have the same selectors as the bundled
 *     artifact's, so the bundled `CrispAztec` client drives it unchanged.
 * Each artifact is registered only when its class is the deployed one, so a later upgrade fails with both class ids instead of a
 * confusing revert. Drop this file when the packages ship the new builds.
 */

type ProofResult = CompressedProofResult & { version?: string }

/** The capsule's fields, each as a 32-byte big-endian word, concatenated. */
export const capsuleHex = (capsule: Capsule): string => `0x${capsule.data.map((field) => field.toBigInt().toString(16).padStart(64, '0')).join('')}`

const artifactOf = async (name: 'CrispAztec' | 'ZKPassportRegistry') =>
  loadContractArtifact((await (name === 'CrispAztec' ? import('./zkpassport-registry/CrispAztec.json') : import('./zkpassport-registry/ZKPassportRegistry.json'))).default as never)

class DeployedCrispAztec extends CrispAztec {
  /** `CrispAztec.connect` with the artifact of the deployed build, checked against the instance's class on the node. */
  static async connectDeployed(session: AztecSession, address: string): Promise<DeployedCrispAztec> {
    const contractAddress = AztecAddress.fromStringUnsafe(address)
    const instance = await session.node.getContract(contractAddress)
    if (!instance) throw new Error(`No contract is deployed at ${contractAddress} on this network`)
    const artifact = await artifactOf('CrispAztec')
    const { id } = await getContractClassFromArtifact(artifact)
    if (!instance.currentContractClassId.equals(id)) {
      throw new Error(`CrispAztec artifact is class ${id} but the contract at ${contractAddress} is class ${instance.currentContractClassId}: swap in the artifact of the deployed build`)
    }
    await session.wallet.registerContract(instance, artifact)
    const contract = Contract.at(contractAddress, artifact, session.wallet)
    const { result } = await contract.methods.get_config().simulate({ from: session.address })
    return new DeployedCrispAztec(session, contract as never, getAddress((result as { interfold: { toString(): string } }).interfold.toString()))
  }

  /** The same contract as sent by another session: each sponsored transaction has an account of its own (`transactionClient` in worker.ts). */
  withSession(session: AztecSession): DeployedCrispAztec {
    return new DeployedCrispAztec(session, this.contract as never, this.interfold)
  }

  /**
   * `onCapsule` gets the proof capsule as the fee service verifies it before a registration ticket (the fields as 32-byte big-endian
   * words, `0x` hex). It is awaited before the transaction is built: the caller asks for the ticket there, because the ticket fixes the
   * gas limits the transaction declares.
   */
  override async register(args: { e3Id: bigint; slot: Address; proof: ProofResult; onCapsule?: (capsule: string) => Promise<void> }) {
    mark('register: read the round')
    const round = await this.getRound(args.e3Id)
    if (!round) throw new Error(`Round ${args.e3Id} is not open on Aztec yet`)
    mark('register: read the config')
    const { zkpassport_registry } = await this.view<{ zkpassport_registry: Parameters<typeof registerZKPassportRegistry>[2] }>(this.contract.methods.get_config())
    mark('register: register the ZKPassport registry')
    await registerZKPassportRegistry(this.session.wallet, this.session.node, zkpassport_registry, await artifactOf('ZKPassportRegistry'))

    const roundId = this.roundIdFor(args.e3Id)
    const slot = BigInt(args.slot)
    const withAge = round.minAge > 0n
    const withNationality = round.nationalityMode !== 0
    mark('register: build the proof capsule')
    const capsule = await registrationCapsule(this.contract.address, this.session.address, args.proof, registrationSubproofs(round))
    await args.onCapsule?.(capsuleHex(capsule))
    const methods = this.contract.methods
    const call =
      withAge && withNationality
        ? methods.register_with_age_and_nationality(roundId, slot)
        : withAge
          ? methods.register_with_age(roundId, slot)
          : withNationality
            ? methods.register_with_nationality(roundId, slot)
            : methods.register(roundId, slot)
    mark('register: send (simulate, prove, send)')
    return this.send(call, [capsule])
  }
}

export type { DeployedCrispAztec }

/** The `crisp_aztec` contract as a voter's session calls it, built for the deployed contract and registry. */
export const connectCrispAztec = (session: AztecSession, address: string) => DeployedCrispAztec.connectDeployed(session, address)
