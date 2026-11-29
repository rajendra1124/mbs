# OCUDU gNB Logging Guide

This guide shows how to capture and inspect OCUDU gNB logs when the gNB is run on the host, not in Docker.

It matches the current lab setup:
- gNB binary: `ocudu/build/apps/gnb/gnb`
- Primary config: `docs/ocudu-host-gnb-b210.yml`
- Log file: `/var/tmp/ocudu_gnb_mbs.log`

## 1. Run gNB in the foreground

The simplest way to see live logs is to run the gNB in a terminal:

```bash
cd /home/raj/chatgpt/sdr-mbs/ocudu
sudo ./build/apps/gnb/gnb -c /home/raj/chatgpt/sdr-mbs/docs/ocudu-host-gnb-b210.yml
```

You will see startup, N2 setup, UE attach, and MBS-related messages directly in the terminal.

## 2. Write logs to a file

The active host-run MBS config writes logs to:

```bash
/var/tmp/ocudu_gnb_mbs.log
```

If you want to confirm the config is using file logging:

```bash
grep -n -A4 -B2 '^log:' /home/raj/chatgpt/sdr-mbs/docs/ocudu-host-gnb-b210.yml
```

Typical log settings in this file:
- `filename: /var/tmp/ocudu_gnb_mbs.log`
- `all_level: info`
- `hex_max_size: 0`

## 3. Tail the log file

When the gNB is running, follow the file in another terminal:

```bash
tail -f /var/tmp/ocudu_gnb_mbs.log
```

If you want to see the most recent entries only:

```bash
tail -n 200 /var/tmp/ocudu_gnb_mbs.log
```

## 4. Filter for important events

Useful filters for common troubleshooting:

```bash
grep -E "N2:|NG Setup|Registration|MBS|error|warning" /var/tmp/ocudu_gnb_mbs.log
```

For attach and core connectivity:

```bash
grep -E "N2: Connection to AMF|gNB started|NG Setup|InitialUEMessage|Registration" /var/tmp/ocudu_gnb_mbs.log
```

For multicast and MBS paths:

```bash
grep -E "MBS|multicast|MRB|MTCH|NGAP|F1AP|E1AP" /var/tmp/ocudu_gnb_mbs.log
```

## 5. Increase log detail if needed

The current MBS config uses `all_level: error`, which keeps logs quiet.
If you need more visibility while debugging, temporarily change:

```yaml
log:
  filename: /var/tmp/ocudu_gnb_mbs.log
  all_level: info
  hex_max_size: 0
```

Then restart the gNB and inspect the file again.

## 6. Capture protocol traces

The config can also write protocol captures:

```yaml
pcap:
  mac_enable: false
  mac_filename: /var/tmp/ocudu_gnb_mbs_mac.pcap
  ngap_enable: false
  ngap_filename: /var/tmp/ocudu_gnb_mbs_ngap.pcap
```

If you enable these fields, copy the captures after a test run:

```bash
cp /tmp/ocudu_gnb_mbs_ngap.pcap ./ocudu_gnb_mbs_ngap.pcap
cp /tmp/ocudu_gnb_mbs_mac.pcap ./ocudu_gnb_mbs_mac.pcap
```

## 7. Common checks

Verify the gNB process is still running:

```bash
pgrep -af '/home/raj/chatgpt/sdr-mbs/ocudu/build/apps/gnb/gnb'
```

Verify the AMF sees the gNB:

```bash
docker logs --tail 120 amf_with_mbs
```

Expected signs:
- `gNB-N2 accepted`
- `N2: Connection to AMF ... completed`
- `Registration complete` for the UE

## 8. Stop the gNB

Stop the foreground process with `Ctrl-C`. If you started it in the background, terminate it by process match:

```bash
pkill -f '/home/raj/chatgpt/sdr-mbs/ocudu/build/apps/gnb/gnb'
```
