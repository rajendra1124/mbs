# 5G MBS Broadcast (PTM) in OCUDU: Rel-17 compliance status and roadmap

Following up on the earlier proposal: several people asked **which parts of the
3GPP Rel-17 MBS specs our OCUDU prototype actually follows**. This post answers
that layer by layer. It covers what works, what's partial, and what's missing.

---

## 1. What is 5G MBS PTM?

**5G Multicast/Broadcast Services (MBS)** were introduced in **3GPP Release 17**.
They let the network send *one* copy of downlink data that *many* UEs receive at
the same time. Without MBS, the network sends one unicast copy per UE.

- **PTM (point-to-multipoint):** the gNB sends one PDSCH, scrambled with a
  **G-RNTI** (group RNTI). Every interested UE in the cell decodes the same
  transmission. Radio cost stays flat no matter how many UEs receive it.
- **PTP (point-to-point):** the same MBS content goes to each UE on its own
  C-RNTI. This is used when few UEs are interested or when radio conditions
  are poor.
- **Broadcast mode:** this is our current focus. UEs can receive in
  RRC_IDLE, RRC_INACTIVE or RRC_CONNECTED. The UE learns the MCCH schedule
  from **SIB20**. It reads the **MCCH** to find the session list, G-RNTIs and
  MRB configuration. Then it receives **MTCH** data. Broadcast uses PTM only
  and has no HARQ feedback.

End-to-end path:
`AF/AS → MB-UPF → (NG-U multicast GTP-U) → gNB → MTCH on G-RNTI → many UEs`

## 2. Applications

- Live video and TV, venues and stadiums, linear broadcast (5G Broadcast).
- Public safety and mission-critical group communication (MCPTT/MCData), and emergency alerts.
- Software and firmware updates to large device fleets (IoT, automotive OTA).
- V2X group messages, and news or data feeds to many devices.
- Private networks, campus and industrial: one-to-many control and media.

## 3. What we have implemented

The base is OCUDU `dev` at `release_26_04-207-g1ba4cdf2ed`, with about 6.3k lines
changed. It has been validated **over the air**:
- Radio: USRP B210, band n78 TDD, 20 MHz, 30 kHz SCS.
- Core: 5G-MAG/Open5GS MBS core (AMF, MB-SMF, MB-UPF, AF/AS).
- UEs: two OAI nrUEs receiving the **same** MTCH. Traffic was text messages and MPEG-TS video.

| Layer | Implemented |
|---|---|
| NGAP | Broadcast Session Setup/Release (request, response, failure). Multicast Session Activation/Deactivation/Update handlers. Multicast Group Paging decode. MBS transfer containers. Location-independent and location-dependent NG-U TNL |
| E1AP | MC Bearer Context Setup/Modification/Release (CU-CP and CU-UP) |
| F1AP | Multicast Context Setup/Modification/Release. Multicast Distribution Setup/Release |
| NG-U | gNB joins the MB-UPF IPv4 multicast group. GTP-U filtered by TEID and source. Per-MRB demux |
| RRC | SIB20-r17 (MCCH repetition, window, modification period), configurable. MCCH-Message-r17 `MBSBroadcastConfiguration-r17` |
| PDCP / RLC | PDCP per broadcast MRB + RLC UM unidirectional DL |
| MAC / Scheduler | MCCH in the SIB20 window. Buffer-aware MTCH on G-RNTI with DCI 1_0 in CFR = CORESET#0 / initial BWP. MTCH LCID from MRB |
| PHY / FAPI | MBS PDSCH in DL_TTI.request and payload in Tx_Data.request |
| Tests | New unit tests: F1AP-DU MBS, F1-U MBS router, MRB bearer. Extended tests: NGAP, E1AP, F1AP-CU, SIB, MAC, scheduler |

## 4. 3GPP Rel-17 compliance status

Legend: ✅ aligned · 🟡 partial / simplified · ❌ not yet · ⚠️ deviates from spec

### Architecture and core interface
| Spec | Item | Status | Notes |
|---|---|---|---|
| TS 23.247 / TS 38.300 §16.10 | Shared NG-U delivery from MB-UPF to NG-RAN (IP multicast) | ✅ | Validated with the 5G-MAG MB-UPF |
| TS 38.300 / TS 38.401 | MBS user plane through CU-UP (PDCP) → F1-U → DU | ⚠️ | Prototype shortcut: the **DU** joins NG-U and runs PDCP. The CU-UP has E1AP context but no MBS user plane yet |

### NGAP (TS 38.413)
| Item | Status | Notes |
|---|---|---|
| Broadcast Session Setup (request, response, failure) | ✅ | Validated over the air |
| Broadcast Session Release | 🟡 | Implemented. Rarely exercised because the test core doesn't release sessions |
| Broadcast Session Modification | ❌ | |
| Multicast Session Activation/Deactivation/Update | 🟡 | Handlers and responses exist. Not validated end to end (we only run a broadcast service) |
| Multicast Group Paging | 🟡 | Decoded. Paging toward UEs not done |
| Broadcast Session Transport (Rel-17 location-dependent) | ❌ | |

### F1AP (TS 38.473) and E1AP (TS 38.463)
| Item | Status | Notes |
|---|---|---|
| F1AP **Broadcast** Context Setup/Modification/Release | ⚠️ | A broadcast session is currently carried over the **Multicast** Context procedures. These need to move to the Broadcast Context procedures |
| F1AP Multicast Distribution Setup/Release (F1-U PTM) | 🟡 | Signalled. The F1-U multicast tunnel isn't used for data because of the split shortcut above |
| E1AP **BC** Bearer Context Setup/Mod/Release | ⚠️ | Currently the **MC** Bearer Context procedures are used. Broadcast needs the BC procedures |
| QoS flow → MRB mapping | 🟡 | One MRB per session, default QoS parameters |

### RRC (TS 38.331)
| Item | Status | Notes |
|---|---|---|
| SIB20-r17, scheduled through SIB1 `si-SchedulingInfo-v1700` | ✅ | Repetition period/offset, window start/duration, modification period |
| `cfr-ConfigMCCH-MTCH` | 🟡 | Not signalled, so the default CFR (CORESET#0 / initial BWP) applies. That is valid, but it limits capacity |
| `searchSpaceMCCH` / `searchSpaceMTCH` | 🟡 | Not signalled explicitly. The gNB reuses the common/paging search space |
| MCCH `MBSBroadcastConfiguration-r17`: session list, TMGI, G-RNTI, MRB list (PDCP/RLC config) | 🟡 | Encoded. `pdsch-ConfigMTCH`, `drx-ConfigPTM` and the neighbour/service-area lists aren't filled yet |
| MCCH change notification and modification-period update | ❌ | |
| MBS Interest Indication, multicast MRB in RRCReconfiguration, PTM/PTP switching | ❌ | Multicast (RRC_CONNECTED) mode |

### MAC / PHY (TS 38.321, TS 38.212/213/214)
| Item | Status | Notes |
|---|---|---|
| G-RNTI-scrambled PDCCH/PDSCH for MTCH | ✅ | Validated over the air |
| MCCH scrambled with **MCCH-RNTI** (0xFFFD) | ⚠️ | Currently SI-RNTI. To be fixed |
| MCCH occasions in the SIB20 window | ✅ | |
| MAC PDU format / LCID for broadcast MTCH and MCCH | 🟡 | MTCH uses a MAC subheader with an MRB-derived LCID. MCCH is sent without a MAC subheader. To be aligned with the LCID table for broadcast DL-SCH |
| G-RNTI allocation | 🟡 | Deterministic pool (0xFE00–0xFEFF). Not configurable yet |
| Link adaptation for PTM (no HARQ feedback) | 🟡 | Fixed MCS (QPSK) and PRBs bounded by CORESET#0. No repetition |
| PTM with HARQ feedback (multicast, Rel-17 PTM scheme 1) | ❌ | |

### PDCP / RLC (TS 38.323, TS 38.322)
| Item | Status | Notes |
|---|---|---|
| RLC UM unidirectional DL for broadcast MRB | ✅ | |
| PDCP for broadcast MRB (no ciphering, no ROHC) | 🟡 | Runs in the DU (see the split deviation) |

**Bottom line:** the **broadcast PTM data path is working over the air**, and the
SIB20, MCCH and G-RNTI MTCH formats follow Rel-17. This is **not yet a
Rel-17-compliant implementation**. The main gaps are:
- the CU-UP/F1-U split
- the Broadcast-Context and BC-Bearer procedures
- MCCH-RNTI
- complete MCCH contents
- multicast mode as a whole

We'd rather state this openly so the upstreaming work targets compliance from the start.

## 5. Roadmap

**Phase 1: Broadcast compliance fixes (DU side)**
- Scramble MCCH with MCCH-RNTI, and align the MAC LCIDs for MCCH and MTCH.
- Complete MCCH contents: `pdsch-ConfigMTCH`, `drx-ConfigPTM`, and MCCH change notification and modification-period handling.
- Signal `searchSpaceMCCH`/`searchSpaceMTCH` and `cfr-ConfigMCCH-MTCH`.
- Make G-RNTI, MCS, PRBs and MTCH slots configurable instead of compile-time constants.

**Phase 2: Correct gNB split and procedures**
- Move the MBS PDCP and NG-U multicast join into the **CU-UP**, and carry data over **F1-U multicast** to the DU.
- Replace the multicast procedures with **F1AP Broadcast Context** and **E1AP BC Bearer Context**.
- Add NGAP Broadcast Session Modification and robust release and failure handling.

**Phase 3: Scale and capacity**
- Support multiple sessions, multiple MRBs per session, and multiple cells.
- Add a dedicated CFR/BWP beyond CORESET#0, use DCI format 4_0 for broadcast, and add PDSCH repetition.

**Phase 4: Multicast mode (RRC_CONNECTED)**
- NGAP multicast session lifecycle end to end, plus group paging.
- MBS Interest Indication, and multicast MRB setup in RRCReconfiguration.
- PTM with HARQ feedback, PTP delivery, and dynamic PTM/PTP switching.

**Phase 5: Verification**
- Integration tests using ZMQ or the DU-high test mode.
- ASN.1 encode/decode conformance tests.
- Interoperability with more UEs: other SDR UE stacks and, where possible, Rel-17 commercial devices.

## How to help or give feedback
- Please point out any spec interpretation you think is wrong. The ⚠️ rows are our known ones.
- Maintainers: we'd welcome guidance on the CU-UP/F1-U MBS design and the config surface before we open MRs. The plan is to send small MRs per layer, in roadmap order.
