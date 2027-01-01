// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Why something was refused, in words, and what a person can do next. The
// reasons are the catalog's (`refuses`), and each has one entry here. A
// reason that is in no catalog file is told as the home says it.

import type { EntryPublishRefusal, EntryPullRefusal } from "./gen/entry.ts";
import type { RegistryAddRefusal, RegistryDefaultsRefusal, RegistryOfferRefusal, RegistrySearchRefusal, RegistrySetRefusal } from "./gen/registry.ts";

type Reason = EntryPublishRefusal | EntryPullRefusal | RegistryAddRefusal | RegistryDefaultsRefusal | RegistryOfferRefusal | RegistrySearchRefusal | RegistrySetRefusal;

const THERE = "in Settings → Registries";

export const REFUSED: Record<Reason, string> = {
  credentials_unavailable: "This CYFR can’t use credentials right now. Try again later, and tell an administrator if it keeps happening.",
  local_stays_home: "Local entries are made here, and no registry has them. Get an entry by its publisher’s name.",
  not_yours_to_publish: "You can only publish a version you built or copied. Make your own copy first.",
  namespace_invalid: "That isn’t a valid namespace, or it’s listed twice. Write it as it appears in an entry’s name.",
  publishing_refused: `The registry refused this key. A publishing key works for one namespace and may have been revoked, or the registry blocked this entry. Check the key ${THERE}.`,
  pulls_open: "Several registries are still answering. Wait a moment, then try again.",
  registries_full: "You have the most registries allowed. Remove one, then add this one.",
  registry_address_invalid: "That isn’t a registry’s address. Write it like https://registry.example, with nothing after it.",
  registry_address_refused: "This CYFR can’t reach that registry’s address. Check the address, or ask an administrator which addresses are allowed.",
  registry_answer_unknown: "The registry’s answer couldn’t be read, or was too large. Check that the address is a registry’s.",
  registry_changed: "This registry’s settings changed while this ran. Try again.",
  registry_credential_gone: `The credential chosen for this registry can no longer be used. Choose another ${THERE}.`,
  registry_credential_missing: `This registry needs a credential. Choose one for it ${THERE}.`,
  registry_credential_unfit: "That credential can’t be used at this registry. Choose one for registries that may be sent to its address as authorization: Bearer {}, or add one in Settings → Credentials.",
  registry_digest_wrong: "What the registry sent didn’t match what it said it was, so none of it was kept. Try again, and tell the registry’s owner if it keeps happening.",
  registry_has_none: "The registry has no such version. Check the entry’s name and version.",
  registry_has_no_list: "This registry doesn’t list what it has. Get an entry from it by name.",
  registry_image_invalid: "That name isn’t an entry at this registry. Check the name.",
  registry_in_use: "A namespace still comes from the registry you’re removing. Choose another registry for it, or remove it too.",
  registry_list_credential_unfit: "This registry shows its list only with a credential, and the one chosen can’t be sent to its list, /v1/entries. Choose one that can, in Settings → Registries.",
  registry_keeps_no_signatures: "This registry keeps no signatures, so a signed release can’t be published there. Publish it to a registry that does.",
  registry_missing: `No registry is chosen for this. Add one ${THERE}.`,
  registry_named_twice: "Each registry is listed once. Remove the second one.",
  registry_not_chosen: `You don’t use this registry. Add it ${THERE} first.`,
  registry_refused: `The registry refused the credential chosen for it. Choose another ${THERE}, or none, which is enough for public entries.`,
  registry_took_down: "The registry took this version down. Get another version.",
  registry_unavailable: "The registry didn’t answer. Try again later.",
  registry_unreachable: `The registry couldn’t be found. Check its address ${THERE}.`,
  release_changed: "This changed since you were shown it. Press Publish this again and read it again.",
  release_not_taken: "The registry took this version down, so it isn’t public there and can’t be published again. Ask the registry’s owner.",
  release_not_there: "The registry accepted this version but now says it doesn’t have it, so its signature wasn’t added. Check the registry before you publish again.",
  release_unknown: "The registry was sent this version but gave no clear answer, so it’s not known whether it’s public. Check the registry before you publish again.",
  signature_missing: `This isn’t signed, and its namespace requires a signature. Ask its publisher for a signed one, or change the namespace ${THERE}.`,
  signature_not_published: "This version is public, but its signature isn’t with it yet. Publish it again to finish.",
  signature_unasked: `This namespace has no signing key here, so its signature couldn’t be checked. Publish without one, or set the namespace’s key ${THERE} first.`,
  signature_unknown: "The registry took this version, and it’s public. No answer came about its signature, so it’s not known whether it was added. Publish it again to make sure.",
  signature_refused: `This isn’t signed by its namespace’s key, so it wasn’t kept. Ask its publisher, or change the key ${THERE}.`,
  signature_version_refused: "The signature must be a Sigstore bundle, version 0.3. Make it with the two lines shown here.",
  signatures_full: "This version is public and already has the most signatures the registry keeps. This one wasn’t added.",
  signer_invalid: "The key must be an ECDSA P-256 public key as PEM, starting with -----BEGIN PUBLIC KEY-----. Paste all of it.",
  version_not_published: "A version with + in it can’t be published. Build it under a plain version.",
  version_published: "The registry already has this version, and it’s different. Build it under a new version.",
};

/** What a refusal with this reason is told as, where a catalog file has it. */
export const told = (reason: string): string | undefined => (Object.hasOwn(REFUSED, reason) ? REFUSED[reason as Reason] : undefined);
