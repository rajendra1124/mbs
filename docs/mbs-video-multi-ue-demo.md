# 5G MBS Multi-nrUE Video Demonstration

This demonstration sends one MPEG-TS stream over one MBS G-RNTI. Every OAI nrUE monitors the same `0xfe01` MTCH and
plays the recovered stream through VLC.

Use media that you own or are licensed to exhibit. Do not download or publicly rebroadcast a commercial music video
without permission.

## 1. Build and restart the gNB

The current video path requires the MTCH MAC-framing and scheduling changes in this workspace:

```bash
cd /home/dwijesek/chatgpt/sdr-mbs-june-10/sdr-mbs
cmake --build ocudu/build --target gnb -j"$(nproc)"

cd docs
sudo ./run-gnb.sh
```

Wait for:

```text
==== gNB started ===
```

## 2. Prepare the video

Convert a licensed source to a low-bitrate MPEG-TS file:

```bash
cd /home/dwijesek/chatgpt/sdr-mbs-june-10/sdr-mbs
ffmpeg -i /path/to/licensed-demo-video.mp4 \
  -vf 'scale=320:-2,fps=12,format=yuv420p' \
  -c:v libx264 -profile:v baseline -preset veryfast -tune zerolatency \
  -b:v 120k -maxrate 140k -bufsize 280k -g 24 \
  -c:a aac -b:a 24k -ar 32000 -ac 1 \
  -muxrate 180k -f mpegts \
  rt-mbs-examples/test/media/demo.ts
```

The AF/AS container sees this file as `/test/media/demo.ts`.

## 3. Create a fresh MBS session

```bash
docker exec test_mbs_af_as sh -lc '
  cd /test
  python3 -m unittest \
    MB_SMF.MBSSessionServiceAPI.MBSSessionServiceOperation.test_create_and_release_mbs_session
'
```

Read the current group and TEID:

```bash
grep -E 'NG-U shared multicast tunnel|Joined multicast group' /tmp/ocudu_gnb_sdr.log | tail -2
```

Example:

```text
Addr=239.0.0.19 TEID=0x32a40000
```

## 4. Start each nrUE and VLC

Copy these two files to the `docs` directory of the OAI checkout on every nrUE laptop:

```text
openairinterface5g/docs/mbs_rlc_relay.py
openairinterface5g/docs/run-nrue-mbs-vlc.sh
```

Then run on each laptop:

```bash
cd /path/to/openairinterface5g/docs
chmod +x mbs_rlc_relay.py run-nrue-mbs-vlc.sh

NRUE_RB=51 \
NRUE_SSB=516 \
NRUE_SCAN_CARRIER=1 \
USRP_SERIAL=<THIS_UE_B210_SERIAL> \
./run-nrue-mbs-vlc.sh
```

The wrapper starts:

1. A relay on `127.0.0.1:5004` that reassembles RLC UM and removes the 12-bit PDCP header.
2. VLC listening for reconstructed MPEG-TS on `127.0.0.1:5005`.
3. `run-nrue-sdr.sh`.

Every nrUE needs its own B210 serial. Configure a unique, provisioned IMSI/key/OPc in each laptop's
`targets/PROJECTS/GENERIC-NR-5GC/CONF/ue.sdr.conf`; the launcher does not modify UICC credentials.

## 5. Start the AF/AS video stream

Replace the example group and TEID with the latest gNB values:

```bash
docker exec test_mbs_af_as python3 /test/tools/mbs_video_stream.py \
  --input /test/media/demo.ts \
  --group 239.0.0.19 \
  --teid 0x32a40000 \
  --bitrate-kbps 180 \
  --loop
```

Stop with `Ctrl+C`.

## 6. Demonstrate PTM

On the gNB:

```bash
tail -f /tmp/ocudu_gnb_sdr.log |
  grep --line-buffered -E 'Accepted G-PDU|MTCH: rnti=0xfe01|PDSCH: rnti=0xfe01|Dropping MBS'
```

On every nrUE:

```bash
tail -f /tmp/oai-nrue-mbs-relay.log
```

A healthy receiver reports increasing `video_datagrams` and `payload` values with `dropped=0`.

For the public demonstration:

1. Show two or more nrUE screens playing the same video.
2. Show one gNB MTCH PDSCH using `rnti=0xfe01`, independent of the number of receivers.
3. Start a second nrUE while the first continues playing.
4. Stop one nrUE and show that the stream and gNB transmission continue for the others.
5. Record AF packet count, each UE relay count, gNB MBS drops, RF errors, and playback duration.

This demonstrates one-to-many PTM delivery. It does not by itself establish complete 3GPP Release 17 conformance.
