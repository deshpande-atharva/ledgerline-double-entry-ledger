# ADR-0040: camt.053.001.08 subset with Ledgerline's own subset schema

- Status: Accepted
- Date: 2026-12-26

## Context

Bank statements so far arrived only in a synthetic CSV format. Banks report statements in
ISO 20022 camt.053, an XML message with many versions and a large optional surface. Ledgerline
needs a well-defined subset it can parse safely and validate, without claiming conformance it
has not tested. XML from outside is also an attack surface (external entities, entity expansion,
external schema or DTD fetches).

The official camt.053 XSD files carry a notice that they are a licensed product that may only be
redistributed upon agreement with SWIFT. They cannot be committed to this repository.

## Options

1. **Version**: camt.053.001.02 (old, still common in legacy bank reporting) or a recent version
   such as camt.053.001.08. The versions differ in structure (for example the entry status is a
   bare code in .02 and a choice `Sts/Cd` in later versions), so one parser cannot honestly accept
   both without separate mapping and tests.
2. **Schema**: vendor the official XSD (not permitted), validate only in code (no schema at all),
   or write Ledgerline's own subset schema from the published message documentation.
3. **Parser**: DOM (simple, whole document in memory as a tree) or StAX streaming.

## Decision

- **camt.053.001.08**, one statement per file, booked entries only (`PDNG` and `INFO` skipped).
  The supported elements are listed in `docs/api/RECONCILIATION.md`; anything else is rejected.
  A `.02` document has a different namespace and is rejected.
- **Ledgerline's own subset schema**, labelled in its header and in the documentation as
  "Ledgerline camt.053 subset schema, derived from the public ISO 20022 message documentation;
  not the official ISO 20022 schema". Element names, nesting and order follow the message
  definition, and it uses the official target namespace
  `urn:iso:std:iso:20022:tech:xsd:camt.053.001.08`. The namespace is needed so that a real
  camt.053.001.08 document within the subset validates unchanged; a private namespace would force
  every bank file to be rewritten before validation and would make the subset schema useless for
  real documents. Some elements optional in the message are required by the subset (for example
  a bank reference), and the subset is stricter than the message elsewhere.
- **An optional `officialCamtSchemaCheck` Gradle task**, outside `check`, validates
  simulator-generated statements against the official XSD from a local, git-ignored path
  (`.iso20022-official/`, a Gradle property or an environment variable). Without the file it fails
  and explains how to obtain it and that it must not be committed.
- **StAX streaming** with a hardened factory: no DTD support, no external entities, any
  `DOCTYPE` rejected, nesting at most 16, at most 10,000 entries. Schema validation uses a
  `SchemaFactory` with secure processing on and external DTD and schema access disabled. The
  content is read from memory only.
- A booked entry maps to the same staged statement line as the CSV format, so matching, postings,
  breaks and the cash check are shared.

This departs from the instruction to vendor the official XSD if permitted: redistribution is not
permitted, so the subset schema plus a local check against the official one replaces it.

## Consequences

- Continuous integration validates against the subset schema only. Conformance with the official
  schema is checked manually and locally, and Ledgerline makes no ISO 20022 conformance or
  certification claim.
- The simulator writes camt.053 statements carrying the same lines as its CSV statements, so the
  two formats are tested against each other.
- Real bank files may use elements outside the subset (structured remittance, multiple
  transactions per entry, batch bookings); they are rejected, not silently mapped.

## Revisit when

- A real bank's statements must be ingested: compare their usage guidelines with the subset, and
  extend the subset and its tests.
- A licence permitting redistribution of the official schema is obtained.
