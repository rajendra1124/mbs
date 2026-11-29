# AF/AS Multicast Testing With a Commercial Phone

This document explains how to use the `test_mbs_af_as` application flow to test 5G multicast in this lab, and what a commercial phone can realistically validate.

## What `af_as` Proves

The AF/AS test path validates the network-side multicast control plane:
- TMGI allocation
- MBS session creation in MB-SMF
- multicast state creation in MB-UPF
- packet forwarding toward the multicast group

It does not, by itself, prove that a commercial phone can decode Release 17 MBS radio traffic.

## What a Commercial Phone Can Verify

A commercial phone can only verify actual multicast reception if all of the following are true:
- The phone is attached to the network and has a working PDU session
- The phone application can join the relevant multicast group
- The RAN and UE stack support the multicast delivery path being tested

In this lab, the phone is usually good for:
- Registration
- PDU session establishment
- IP reachability
- Observing whether multicast forwarding exists in the core

For actual multicast playback or reception, you need a receiver app that can bind to the UE data interface and join the multicast group.

## Prerequisites

- `rt-mbs-examples` 5G core is running in Docker
- OCUDU gNB is running on the host
- UE is attached and has `tun_srsue`
- `test_mbs_af_as` container is running

## Step 1: Create the MBS Session

Run the API tests from the AF/AS toolbox:

```bash
cd /home/raj/chatgpt/sdr-mbs/rt-mbs-examples
docker exec test_mbs_af_as sh -c 'cd /test && python3 -m unittest MB_SMF.TMGIServiceAPI.TMGIAllocateServiceOperation.test_tmgi_allocate'
docker exec test_mbs_af_as sh -c 'cd /test && python3 -m unittest MB_SMF.MBSSessionServiceAPI.MBSSessionServiceOperation'
```

Expected result:
- TMGI allocation returns HTTP 200
- MBS session creation returns HTTP 200 or 201

## Step 2: Confirm Multicast State in the Core

Check the MB-UPF log for the multicast group and session state:

```bash
docker logs --tail 200 upf_mb-upf | grep -E "MBS Sessions|gtp_connect\\(\\) \\[239\\.|UE F-SEID|UPF-Sessions" || true
```

Expected signs:
- `Number of MBS Sessions in UPF is now 1`
- `gtp_connect() [239.0.0.x]:2152`

## Step 3: Send Test Multicast Traffic

Send UDP packets from the AF/AS test container to the group shown in the MB-UPF log:

```bash
docker exec test_mbs_af_as python3 -c 'import socket,time; group="239.0.0.4"; port=2152; s=socket.socket(socket.AF_INET,socket.SOCK_DGRAM,socket.IPPROTO_UDP); s.setsockopt(socket.IPPROTO_IP,socket.IP_MULTICAST_TTL,1); [print("sent MBS test packet %03d to %s:%d" % (i, group, port)) or s.sendto(("MBS test packet %03d\n" % i).encode(), (group, port)) or time.sleep(0.2) for i in range(1,11)]'
```

Replace `239.0.0.4` with the active multicast group from the log if it differs.

## Step 4: Validate on the UE Side

First confirm the UE is still attached:

```bash
ip addr show tun_srsue
ping -I tun_srsue -c 4 -W 2 10.45.0.1
```

Then test whether your phone-side application can receive multicast on the active group.

If your phone does not have a multicast-capable app, then you can still prove:
- the core accepted the MBS session
- the multicast group exists
- the packets were sent toward the multicast group

But you cannot claim end-to-end radio multicast reception on the phone.

## Pass Criteria

- AF/AS tests return success
- MB-UPF log shows multicast forwarding state
- UE remains registered and has a PDU session
- If the phone app supports multicast reception, it receives the test packets

## Practical Limitation

Most commercial phones and stock apps are not enough to prove Release 17 MBS reception. For a real end-to-end test you need:
- a receiver application that joins the multicast group
- a UE stack path that actually supports the multicast delivery mode being exercised
- over-the-air radio validation, not only core signaling
