import { registerZKPassportRegistry, PROOF_CAPSULE_SLOT, fetchOuterVk } from '@zkpassport/aztec'
import { getProofData } from '@zkpassport/utils'
import { registrationSubproofs } from '@crisp-e3/aztec'
import { CrispAztec, assembleProofCapsule, outerPublicInputCount, type CompressedProofResult, type RoundParams } from '@crisp-e3/aztec/passport'
import type { AztecSession } from '@crisp-e3/aztec'
import { loadContractArtifact } from '@aztec-labs/aztec.js/abi'
import { AztecAddress } from '@aztec-labs/aztec.js/addresses'
import { Contract } from '@aztec-labs/aztec.js/contracts'
import { Fr } from '@aztec-labs/foundation/curves/bn254'
import { getContractClassFromArtifact } from '@aztec-labs/stdlib/contract'
import { Capsule } from '@aztec-labs/stdlib/tx'
import { getAddress, type Address } from 'viem'
import { mark } from './trace'

/*
 * The deployed `CrispAztec` and ZKPassport registry were built after `@crisp-e3/aztec` 0.29.0 and `@zkpassport/aztec` 0.1.0-beta shipped, and
 * differ from what those packages bundle:
 *   - the registry was upgraded on 2 Dec 2025 (artifact `./zkpassport-registry/ZKPassportRegistry.json`);
 *   - `CrispAztec` verifies registrations with the ZKPassport verifier that binds the chain, whose proof capsule ends with the circuits
 *     version (`vk ‖ proof ‖ public_inputs ‖ circuit_version`), and its class is the one of `./zkpassport-registry/CrispAztec.json`
 *     (CRISP PR #27, branch fix/aztec-zkpassport-chain-bind, commit 3c0ebae). Its functions have the same selectors as the bundled
 *     artifact's, so the bundled `CrispAztec` client drives it unchanged.
 * Each artifact is registered only when its class is the deployed one, so a later upgrade fails with both class ids instead of a
 * confusing revert. Drop this file when the packages ship the new builds.
 */

/** `ProofResult.version` ("0.23.0") as the registry keys vks by it: major, minor and patch as 2-byte numbers left-aligned in 32 bytes. */
const packCircuitVersion = (version: string): bigint => {
  const parts = version.split('.').map(Number)
  if (parts.length !== 3 || parts.some((n) => !Number.isInteger(n) || n < 0 || n > 0xffff)) throw new Error(`Invalid circuits version: ${version}`)
  return (BigInt(parts[0]) << 240n) | (BigInt(parts[1]) << 224n) | (BigInt(parts[2]) << 208n)
}

type ProofResult = CompressedProofResult & { version?: string }

/** The registration proof capsule of the deployed verifier: the outer vk, the proof, its public inputs and the circuits version. */
export async function registrationCapsule(contract: AztecAddress, sender: AztecAddress, result: ProofResult, subproofs: 4 | 5 | 6): Promise<Capsule> {
  if (!result.proof || !result.vkeyHash || !result.version) {
    throw new Error('A compressed ZKPassport proof result carries the outer proof, its vkey hash and the circuits version')
  }
  const { proof, publicInputs } = getProofData(result.proof, outerPublicInputCount(subproofs))
  const vk = await fetchOuterVk(result.vkeyHash)
  const fields = [...assembleProofCapsule({ vk, proof, publicInputs }, subproofs), new Fr(packCircuitVersion(result.version))]
  return new Capsule(contract, new Fr(PROOF_CAPSULE_SLOT), fields, sender)
}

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
   * `get_round` of the deployed build. CRISP `12f0f22` renamed the round's `input_limit` to `census_limit` (it now caps the census),
   * and `@crisp-e3/aztec` 0.29.0's `getRound` still reads `input_limit`, so it threw on `BigInt(undefined)`. Same result shape;
   * `inputLimit` carries the census limit, which nothing in this engine reads.
   */
  override async getRound(e3Id: bigint): Promise<RoundParams | undefined> {
    if ((await this.logs('RoundOpened', { e3Id })).length === 0) return undefined
    const round = await this.view<Record<string, unknown>>(this.contract.methods.get_round(this.roundIdFor(e3Id)))
    const big = (name: string) => BigInt(round[name] as bigint | string | number)
    return {
      numOptions: big('num_options'),
      credits: big('credits'),
      inputStart: big('input_start'),
      inputEnd: big('input_end'),
      inputLimit: big('census_limit' in round ? 'census_limit' : 'input_limit'),
      scopeHash: big('scope_hash'),
      minAge: big('min_age'),
      allowMockDocuments: Boolean(round.allow_mock_documents),
      nationalityMode: Number(round.nationality_mode),
      nationalityCommitment: big('nationality_commitment'),
    }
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
