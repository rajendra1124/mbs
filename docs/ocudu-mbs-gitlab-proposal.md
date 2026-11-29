# Proposal: 3GPP Rel-17 5G MBS (Broadcast, PTM) support in the OCUDU gNB

## Summary

We have a working prototype of **5G Multicast/Broadcast Services (MBS)** in the
OCUDU gNB. It has been tested **over the air on SDR (USRP B210)**. A 5G-MAG/Open5GS
MBS core (AMF, MB-SMF, MB-UPF, AF/AS) creates a broadcast session. The gNB joins
the MB-UPF's shared NG-U multicast tunnel and sends the traffic as PTM on
MCCH/MTCH, addressed with a G-RNTI. Two OAI nrUEs received the same MTCH
transmission at once. We tested two traffic types: timestamped text messages and
MPEG-TS video (about 220 kbit/s).

We'd like to contribute this upstream in stages and agree with maintainers on
the right architecture, especially the CU-UP/F1-U split described under
"Known deviations".

## Base version

| Item | Value |
|---|---|
| Upstream repo | https://gitlab.com/ocudu/ocudu |
| Branch | `dev` |
| Base commit | `1ba4cdf2ed` ("cu_cp: add unit test for RRC Release with NR redirection"), 2026-05-05 |
| `git describe` | `release_26_04-207-g1ba4cdf2ed`, which is **26.04 + 207 commits** |
| Change size | 111 files modified, ~4,560 lines added / 78 removed, plus 13 new files (~1,800 lines) |
| 3GPP baseline | Rel-17 ASN.1 already in tree (NGAP, F1AP, E1AP, RRC `MCCH-Message-r17`, `SIB20-r17`) |

## Test setup

| Component | Version / setting |
|---|---|
| gNB | OCUDU (above), monolithic `gnb` app, UHD driver |
| RF | USRP B210 (USB 3), band n78 TDD, 20 MHz, SCS 30 kHz, ARFCN 632628 |
| Core | 5G-MAG `rt-mbs-examples` (Open5GS-based AMF/MB-SMF/MB-UPF + AF/AS test container) |
| UE | OAI nrUE `2026.w22` (`26efcc4989`), with UE-side MBS receive changes |
| PLMN / slice | 99970, SST 1 / SD ffffff |
| Traffic | AF/AS → MB-UPF → IPv4 multicast GTP-U → gNB; text (1 msg/s) and MPEG-TS video (~220 kbit/s) |

## What is implemented

### NGAP (CU-CP)
- Decodes and handles these messages:
  - `BroadcastSessionSetupRequest` / `BroadcastSessionReleaseRequest`
  - `MulticastSessionActivation`, `MulticastSessionDeactivation` and `MulticastSessionUpdate` requests
  - `MulticastGroupPaging` (received and routed)
- Unpacks the MBS transfer containers:
  - `MBSSessionSetupOrModRequestTransfer`
  - Multicast session activation, deactivation and update transfers
- Extracts TMGI/NID, MBS area session ID, QoS flow list, and shared NG-U multicast TNL info. Supports both location-independent and location-dependent TNL.
- Sends Response/Failure messages back to the AMF.

### CU-CP routing
- New `cu_cp_mbs_session_id` and MBS session types (`cu_cp_types.h`).
- Routes MBS sessions from NGAP to E1AP and F1AP through new adapters.

### E1AP (CU-CP ↔ CU-UP)
- New `e1ap_mbs_bearer_context_manager` interface, with types in `e1ap/common/e1ap_mbs_bearer_context_update.h`.
- MBS Bearer Context **Setup / Modification / Release** on both the CU-CP side and the CU-UP side.
- CU-UP manager stores the MBS context (CU-UP MBS E1AP ID, MRB↔QoS-flow mapping, NG-U TNL).

### F1AP (CU ↔ DU)
- CU sends `MulticastContextSetup`, `MulticastContextModification` and `MulticastContextRelease`. MRB setup lists include the flows mapped to each MRB and the PDCP SN length.
- CU sends `MulticastDistributionSetup` and `MulticastDistributionRelease` with PTM F1-U context usage.
- DU handles all of the above, allocates the gNB-DU MBS F1AP ID, and keeps per-session MRB configuration.

### F1-U / NG-U (new module `lib/f1u/mbs/`)
- `mbs_ngu_receiver`: joins the IPv4 multicast group from the MB-UPF and filters GTP-U by TEID and, optionally, by source address.
- `f1u_mbs_router` and `f1u_mbs_demux_session`: an MBS TEID pool, plus demultiplexing of G-PDUs into per-MRB queues.

### DU manager / RRC system information
- **SIB20-r17** (`sib20_info`) gives the MCCH repetition period/offset, the window start/duration, and the modification period.
  - SIB20 is encoded in `asn1_sys_info_packer` and listed in `sib_type_info_v1700`.
  - It can be scheduled from config (`sib_mapping: 20`, see `configs/sibs.yml`).
- **MCCH**: encodes `MCCH-Message-r17 / MBSBroadcastConfiguration-r17`, including the session info with TMGI and G-RNTI.
- G-RNTI is derived from the DU MBS F1AP ID (for example `0xfe01`).

### MAC / RLC / PDCP (DU)
- `mbs_mrb_bearer`: a per-MRB downlink queue backed by a PDCP entity and an RLC **UM unidirectional DL** entity. It produces the MTCH transport blocks.
- `mac_mbs_information_handler`: MBS context setup/release and buffer-state reporting into MAC.

### Scheduler
- New `scheduler_mbs_handler` interface for context setup/release and per-MRB buffer state.
- `cell_scheduler::schedule_mbs()`:
  - **MCCH** goes in the SIB20 window on the common/paging search space.
  - **MTCH** is buffer-aware, uses PDSCH with DCI 1_0, and is addressed with the G-RNTI.
- Takes MBS PDSCH into account in the resource grid and the UE/fallback allocators.
- If a stale session reuses a G-RNTI, it is evicted.
- Result logging prints MTCH/MCCH grants.

### FAPI adaptor
- MBS PDSCH PDUs (`dl_mbs_allocation`) go into `DL_TTI.request`, and MBS payloads go into `Tx_Data.request`.

### Configuration and tests
- `du_high` config: CLI schema, validator and translator support for SIB20/MBS. Sample configs are updated.
- New unit tests:
  - `f1ap_du_mbs_test`
  - `f1u_mbs_router_test`
  - `mbs_mrb_bearer_test`
- Existing unit tests are extended:
  - `ngap`, `e1ap` (CU-CP and CU-UP), `f1ap_cu_test`
  - `sib_test`, `mac_cell_processor_test`
  - `scheduler_no_ue_test`, `sched_prb_test`

## Validated end to end (over the air)
1. The gNB connects to the AMF over N2.
2. The AF/AS creates a broadcast session. MB-SMF allocates the TMGI, and MB-UPF creates the multicast tunnel.
3. The gNB receives the NGAP broadcast session setup. Then F1AP multicast context and distribution setup completes, and SIB20 and MCCH are broadcast.
4. The gNB joins the multicast group and ingests GTP-U G-PDUs. MTCH is scheduled on PDCCH/PDSCH with G-RNTI `0xfe01`.
5. Two OAI nrUEs decode the same MTCH. Timestamped text and continuous MPEG-TS video play back on both.

## Known deviations and limitations (to discuss with maintainers)
- **User-plane split shortcut:** In this prototype the **DU** joins the NG-U multicast and runs PDCP and RLC for the MRB, with a co-located gNB. In the 3GPP architecture, MBS PDCP sits in the **CU-UP** and reaches the DU over a multicast F1-U tunnel.
  - E1AP MBS contexts exist, but the CU-UP doesn't carry user-plane traffic yet.
  - This is the main item to redesign before upstreaming.
- **MTCH resources** use DCI 1_0 in the common search space. PRBs are limited to the CORESET#0 width, which is about 24 PRB.
  - MCS is a compile-time constant (index 6, QPSK).
  - MTCH skips the CSI-RS slots (2–4).
  - All of these should become configuration options.
- **MCCH contents** are minimal. There's no MCCH change notification or full modification-period handling.
- Only **PTM broadcast** is supported. These are missing:
  - multicast (RRC_CONNECTED) PTP/PTM switching
  - UE interest indication / MBS assistance
  - multicast group paging toward UEs
- Single session and single MRB per cell have been tested. Multi-session, multi-MRB and multi-cell haven't been validated.
- No commercial UE interoperability or conformance testing yet. Testing used OAI nrUE only.
- Failure, update and deactivation paths are only partly exercised, because the core test image doesn't release sessions cleanly.

## Proposed upstreaming plan (separate MRs)
1. **ASN.1 / SIB20 + MCCH encoding** in the DU manager, with config and unit tests.
2. **Scheduler + MAC + FAPI**: G-RNTI MCCH/MTCH scheduling, with configurable MCS/PRB/slots.
3. **NGAP broadcast session procedures** with CU-CP routing.
4. **F1AP multicast context and distribution procedures** on CU and DU.
5. **E1AP MBS bearer context + CU-UP MBS PDCP**, plus the **multicast F1-U** tunnel (aligned with the 3GPP split).
6. **Integration test** using ZMQ or the DU-high test mode, with a sample config and documentation.
7. Later: multicast sessions (PTP/PTM switching, UE interest indication, group paging).

## Questions for maintainers
- Is MBS broadcast on the roadmap? Is there an existing design or branch we should align with?
- What's the preferred placement of the MBS user plane (CU-UP PDCP plus F1-U multicast) and its threading/executor model?
- What's the preferred configuration surface (an `mbs:` section in the cell config, or extending `sibs`)?
- What test expectations apply (unit tests only, or an integration test with ZMQ/test mode)?
- What are the contribution logistics (CLA/DCO, MR size)? Per CONTRIBUTING.md, we confirm we know of no patent license requirement beyond 3GPP.

## Artifacts we can share
- The patch set (rebased onto current `dev` on request).
- The gNB config for B210/n78 and the run scripts.
- gNB logs showing MTCH/MCCH scheduling on G-RNTI, plus a demo video of the text and video broadcast to 2 UEs.
- Measurement scripts: MTCH throughput, TBS, slot usage, GTP-U ingest rate, RLC backlog.
