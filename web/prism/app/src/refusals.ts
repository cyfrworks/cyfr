// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Why something was refused, in words, and what a person can do next. The
// reasons are the catalog's (`refuses`), and each has one entry here. A
// reason that is in no catalog file is told as the home says it.

import type { EntryPublishRefusal, EntryPullRefusal } from "./gen/entry.ts";
import type { RegistryAddRefusal, RegistryDefaultsRefusal, RegistryOfferRefusal, RegistrySearchRefusal, RegistrySetRefusal } from "./gen/registry.ts";

type Reason = EntryPublishRefusal | EntryPullRefusal | RegistryAddRefusal | RegistryDefaultsRefusal | RegistryOfferRefusal | RegistrySearchRefusal | RegistrySetRefusal;

const THERE = "in Settings, under Registries";

export const REFUSED: Record<Reason, string> = {
  credentials_unavailable: "Your CYFR cannot use credentials just now. Try again later, and tell whoever runs it if it stays so.",
  local_stays_home: "What is called local is made here, and no registry has it. Get an entry by its publisher’s name.",
  not_yours_to_publish: "Only a version you built or made from another is yours to publish. Make a copy of your own first.",
  namespace_invalid: "That is not a namespace a registry can have, or it is listed twice. Write it as it stands in an entry’s name.",
  publishing_refused: `The registry did not let this key publish this. A publishing key is for one namespace and may have been ended, or the registry blocked what is in it. Check the key ${THERE}.`,
  pulls_open: "Several registries are still being asked. Wait for one to answer, then try again.",
  registries_full: "There are as many registries as there may be. Remove one, then add this one.",
  registry_address_invalid: "A registry’s address is like https://registry.example, with nothing after it. Write it so.",
  registry_address_refused: "Your CYFR does not reach that registry’s address. Check the address, or ask whoever runs your CYFR which addresses are allowed.",
  registry_answer_unknown: "The registry answered something your CYFR does not read, or more than it reads. Check that its address is a registry’s.",
  registry_changed: "What is chosen for this registry was changed meanwhile, and nothing more was asked of it. Try again.",
  registry_credential_gone: `The credential chosen for this registry can no longer be used. Choose another for it ${THERE}.`,
  registry_credential_missing: `The registry gives this to nobody without a credential. Choose one for it ${THERE}.`,
  registry_credential_unfit: "That credential cannot be used at this registry. Choose one you keep for registries that may be sent to its address, as authorization: Bearer {}, or add one under Credentials.",
  registry_digest_wrong: "What the registry sent is not what it says it is, and none of it was kept. Try again, and tell whoever runs the registry if it stays so.",
  registry_has_none: "The registry has no such version. Check the entry’s name and its version.",
  registry_has_no_list: "This registry does not say what it has. Get an entry from it by its name.",
  registry_image_invalid: "What the registry has under this name is no entry. Check the name.",
  registry_in_use: "A namespace still comes from a registry that is to go. Choose where it comes from then, or let it go too.",
  registry_list_credential_unfit: "This registry shows what it has to nobody without a credential, and the one chosen for it may not be sent to its list, /v1/entries. Choose one that may, in Settings, under Registries.",
  registry_keeps_no_signatures: "This registry keeps no signatures beside a release, so a signed one cannot be published there. Publish it to a registry that does.",
  registry_missing: `No registry is chosen for this. Add one ${THERE}.`,
  registry_named_twice: "Each registry is listed once. Take the second one out.",
  registry_not_chosen: `This registry is none you use. Add it ${THERE}, first.`,
  registry_refused: `The registry refused the credential chosen for it. Choose another for it ${THERE}, or ask whoever runs the registry to let it in.`,
  registry_took_down: "The registry took this version down. Get another version.",
  registry_unavailable: "The registry gave no answer just now. Try again later.",
  registry_unreachable: `The registry could not be found. Check its address ${THERE}.`,
  release_changed: "This is not what you were shown any more. Press Publish this again and read it anew.",
  release_not_taken: "The registry took this version down, so it is not public there and takes nothing more. Ask whoever runs the registry.",
  release_not_there: "The registry took this version and says now that it has none such, so its signature was not added. Look at the registry before you publish it again.",
  release_unknown: "The registry was handed this version and gave no clear answer, so whether it is public is not known. Look whether the registry has it before you publish it again.",
  signature_missing: `This is not signed, and its namespace is held to a key. Ask its publisher for a signed one, or change the namespace ${THERE}.`,
  signature_not_published: "This version is public, but its signature is not beside it yet. Publish it again to finish.",
  signature_unasked: `This namespace is held to no key here, so nobody could check a signature of it. Publish it without one, or hold the namespace to its key ${THERE} first.`,
  signature_unknown: "The registry took this version, and it is public. No answer came about its signature, so whether that is beside it is not known. Publish it again to make sure.",
  signature_refused: `This is not signed by the key its namespace is held to, and was not kept. Ask its publisher, or change the key ${THERE}.`,
  signature_version_refused: "The signature has to be a Sigstore bundle of version 0.3. Make it with the two lines shown here.",
  signatures_full: "This version is public and has as many signatures as the registry keeps. This one was not added.",
  signer_invalid: "The key is an ECDSA P-256 public key as PEM: it begins with -----BEGIN PUBLIC KEY-----. Paste all of it.",
  version_not_published: "A version with + in it cannot be published. Build it under a plain version.",
  version_published: "The registry has this version already, and it is not this one. Build it under a new version.",
};

/** What a refusal with this reason is told as, where a catalog file has it. */
export const told = (reason: string): string | undefined => (Object.hasOwn(REFUSED, reason) ? REFUSED[reason as Reason] : undefined);
