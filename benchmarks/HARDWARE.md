# Measuring on RDMA hardware

Every RDMA number published in this repository so far comes from Soft-RoCE, a software implementation of RoCE inside
the kernel that shares the CPUs with the server and the load generator. In the matrix it is slower than TCP in all six
rows [C6]; those rows describe software behavior, not RDMA. This document is the procedure for the measurement that
is still missing: the same components on two hosts with RDMA network adapters.

`benchmarks/tools/run.py` drives a single host over loopback and does not yet run a server on one host and the load
generator on another ("cross-host runs" in [`docs/ROADMAP.md`](../docs/ROADMAP.md)). The steps below therefore use the
tools directly. Their raw output has the same format as the files of a `run.py` run, so it can be kept and later
aggregated by the same tools.

## Contents

1. [Hardware and software](#1-hardware-and-software)
2. [Preparing both hosts](#2-preparing-both-hosts)
3. [Environment record](#3-environment-record)
4. [Hardware baseline with perftest](#4-hardware-baseline-with-perftest)
5. [Transport: rdmaduct](#5-transport-rdmaduct)
6. [Cache: arenakv over RDMA and TCP](#6-cache-arenakv-over-rdma-and-tcp)
7. [KV-cache trace replay](#7-kv-cache-trace-replay)
8. [Comparison with KV-cache systems](#8-comparison-with-kv-cache-systems)
9. [Keeping the results](#9-keeping-the-results)
10. [Troubleshooting](#10-troubleshooting)

## 1. Hardware and software

| Item | Minimum | Notes |
|---|---|---|
| hosts | two, bare metal | a virtual machine adds a virtualization layer to the receive path; SR-IOV virtual functions work but must be recorded |
| adapters | one RDMA adapter per host with reliable-connection support: NVIDIA ConnectX-4 Lx or newer (RoCE v2 or InfiniBand), or another verbs provider | both hosts with the same model and firmware |
| link | back-to-back cable, or one switch | for RoCE through a switch, PFC or ECN as configured on the switch; record which |
| software | Linux with `rdma-core`, `libibverbs-dev`, `librdmacm-dev`, `ibverbs-utils`, `rdmacm-utils`, `perftest`; gcc 13 or clang 18 | the distribution's inbox driver suffices; record the driver and firmware versions |
| this repository | the same commit on both hosts, built with `make` (RDMA enabled) | `make test` with `DUCT_TEST_ADDR` set must pass on both hosts before any measurement |

In the commands below, `SERVER` is the IPv4 address of the RDMA interface of the server host, `CLIENT` that of the
client host, `DEV` the verbs device (`mlx5_0`), and `IF` the network interface of that device.

## 2. Preparing both hosts

```
ibv_devinfo -d DEV                   # state PORT_ACTIVE, link_layer Ethernet (RoCE) or InfiniBand
rdma link show                       # the device, its port and its network interface
ulimit -l unlimited                  # memory registration (or memlock in /etc/security/limits.conf)
sudo cpupower frequency-set -g performance
cat /sys/class/net/IF/device/numa_node   # the NUMA node of the adapter
lscpu -e                             # cores of that node
```

- **MTU.** For RoCE, an Ethernet MTU of 9000 on `IF` on both hosts (and on the switch) gives an RDMA MTU of 4096;
  `ibv_devinfo -v -d DEV | grep active_mtu` shows it. Record it in either case.
- **CPU placement.** Run the server and the load generator on cores of the adapter's NUMA node, one logical CPU per
  physical core, with no other load on those cores. `arenakvd` is placed with `taskset -c`, `kvpace` with `--pin`.
- **Other load.** Stop services and containers that use CPU, as for a loopback run
  ([`RUNNING.md`](RUNNING.md#2-preparing-the-machine)).
- **Correctness first.** On each host, `DUCT_TEST_ADDR=SERVER make test` (or `CLIENT` on the client host) runs the RDMA
  suites on the hardware. A failing suite makes the measurement meaningless; report it as described in
  [`CONTRIBUTING.md`](../CONTRIBUTING.md#reporting-problems).

## 3. Environment record

Create one directory for the run and record the environment of both hosts in it before measuring:

```
RUN=benchmarks/data/$(date +%F)-hw1
mkdir -p $RUN/transport $RUN/matrix $RUN/perftest
for h in server client; do
  # run on each host, then copy the file into $RUN
  { uname -a; cat /etc/os-release; lscpu; numactl --hardware; ibv_devinfo -v -d DEV;
    ethtool -i IF; ethtool IF; ip link show IF; rdma link show; gcc --version | head -1;
    git rev-parse HEAD; git status --short | wc -l;
    cat /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor | sort | uniq -c; } > env-$h.txt
done
```

Record as well how the hosts are connected (back to back or the switch model) and the flow-control setting.

## 4. Hardware baseline with perftest

perftest measures what the adapters and the link deliver without any software above verbs. Its numbers are the
upper bound for every later step; a large gap between perftest and rdmaduct points at the transport, a small one at
the hardware. `-R` connects through the RDMA connection manager, as rdmaduct does.

```
# server host                                   # client host
ib_send_lat  -d DEV -R -a -F                    ib_send_lat  -d DEV -R -a -F SERVER  > $RUN/perftest/send_lat.txt
ib_write_lat -d DEV -R -a -F                    ib_write_lat -d DEV -R -a -F SERVER  > $RUN/perftest/write_lat.txt
ib_read_lat  -d DEV -R -a -F                    ib_read_lat  -d DEV -R -a -F SERVER  > $RUN/perftest/read_lat.txt
ib_send_bw   -d DEV -R -a -F --report_gbits     ib_send_bw   -d DEV -R -a -F --report_gbits SERVER > $RUN/perftest/send_bw.txt
ib_write_bw  -d DEV -R -a -F --report_gbits     ib_write_bw  -d DEV -R -a -F --report_gbits SERVER > $RUN/perftest/write_bw.txt
```

Start each server-side command before its client-side counterpart. `-a` sweeps the message sizes; `-F` suppresses
the CPU frequency warning, so the governor setting of section 2 matters.

## 5. Transport: rdmaduct

`duct_bench` measures round-trip latency (ping-pong) and one-way streaming throughput for each message size. Run it
over RDMA with both waiting strategies, and over TCP on the same interface, so that the TCP row uses the same adapter
and link:

```
B=rdmaduct/build/$(uname -m)/duct_bench
SIZES=64,256,1024,4096,16384,65536,262144,1048576

# server host, one at a time (each serves until stopped with Ctrl-C)
taskset -c 2 $B server --transport rdma --wait poll  --addr SERVER --port 7700
taskset -c 2 $B server --transport rdma --wait event --addr SERVER --port 7700
taskset -c 2 $B server --transport tcp               --addr SERVER --port 7700

# client host, matching each server above; repetitions r1 to r5
for r in 1 2 3 4 5; do
  taskset -c 2 $B client --transport rdma --wait poll  --addr SERVER --port 7700 --sizes $SIZES \
      --pingpong 5000 --stream 20000 --out $RUN/transport/rdma-poll-r$r.json
done
```

Run the `event` and `tcp` client loops the same way with `--wait event` or `--transport tcp`, writing
`rdma-event-r$r.json` and `tcp-poll-r$r.json`. The loopback runs of the published data use the same options
(`suite_transport` in [`tools/run.py`](tools/run.py)).

What to look at: the ping-pong mean and p99 against `ib_send_lat` at the same size, and the streaming payload rate
against `ib_send_bw`. Poll waiting trades a busy core for lower latency; event waiting shows the cost of
completion-channel wake-ups.

## 6. Cache: arenakv over RDMA and TCP

The workloads are those of the matrix suite (`WORKLOADS` in [`tools/run.py`](tools/run.py)): 64-byte values,
16 KiB values, and the KV-cache scenario. The server gets one or four cores; the load generator runs on the client
host, so it no longer competes with the server for CPUs, which was a limit of the loopback four-CPU rows
([`METHODOLOGY.md`](METHODOLOGY.md#threats-to-validity)).

```
# server host: one of these per configuration, restarted for every run
taskset -c 2       arenakv/build/$(uname -m)/arenakvd --transport rdma --wait poll  --addr SERVER --port 7600 --capacity 4G --threads 1
taskset -c 2,4,6,8 arenakv/build/$(uname -m)/arenakvd --transport rdma --wait event --addr SERVER --port 7600 --capacity 4G --threads 4
taskset -c 2,4,6,8 arenakv/build/$(uname -m)/arenakvd --transport tcp               --addr SERVER --port 7600 --capacity 4G --threads 4

# client host
K=kvpace/build/$(uname -m)/kvpace
SMALL="--keys 100000 --value-size 64 --read-ratio 0.9 --dist uniform"
BLOCK="--keys 20000 --value-size 16384 --read-ratio 0.9 --dist uniform"
KVC="--scenario kvcache --block-size 16384 --groups 16 --shared-blocks 32 --turn-blocks 8 --active-conv 256 \
     --max-turns 16 --new-conv-prob 0.05 --theta 0.9"
$K --driver native --driver-opt transport=rdma --driver-opt wait=poll --host SERVER --port 7600 \
   --threads 4 --pin 2,4,6,8 --duration 8 --warmup 3 $SMALL \
   --label arenakv-rdma-poll-4cpu-small --out $RUN/matrix/arenakv-rdma-poll-4cpu-small-r1.json
```

Repeat for every combination of transport (`rdma` with `wait=poll`, `rdma` with `wait=event`, `tcp`), server cores
(1, 4) and workload (`$SMALL`, `$BLOCK`, `$KVC`), five repetitions each, in a shuffled order so that drift of the
hosts does not line up with one configuration (as `interleave()` in `run.py` does). The `wait` option of the client
should match the server's `--wait`. For the pipelining effect add `--conns-per-thread 4 --pipeline 1` and
`--pipeline 32`, as in the pipeline suite.

`--server-pid` reads the server's CPU time from `/proc` and works only when server and client share a host. For the
server CPU time per operation, sample it on the server host during the measurement:

```
pidstat -u -p $(pgrep -x arenakvd) 1 > $RUN/matrix/<name>-r<n>.cpu.txt
```

What to look at: throughput and p99 latency of `rdma-poll` and `rdma-event` against `tcp` on the same adapter, and the
server CPU time per operation. The question this answers is the one in the roadmap's gate: whether the transport
without kernel involvement gives the store a clear, repeatable advantage.

## 7. KV-cache trace replay

`kvpace` replays traces in the format published by the Mooncake project (JSON lines with `timestamp` and `hash_ids`;
[`../kvpace/docs/USAGE.md`](../kvpace/docs/USAGE.md)). With a trace file copied to the client host:

```
$K --driver native --driver-opt transport=rdma --driver-opt wait=poll --host SERVER --port 7600 \
   --threads 4 --pin 2,4,6,8 --scenario kvcache --trace conversation_trace.jsonl --block-size 16384 \
   --trace-speed 0 --label arenakv-rdma-trace --out $RUN/matrix/arenakv-rdma-trace-r1.json
```

`--trace-speed 0` sends requests back to back, which measures capacity; `--trace-speed 1` keeps the trace's arrival
times, which measures latency at the trace's load. Record which trace file was used and its checksum.

## 8. Comparison with KV-cache systems

For the KV-cache use case the systems to compare against are those built for it, not general-purpose caches: Mooncake
Store with its Transfer Engine, LMCache with its storage backends, InfiniStore, and transfer libraries such as NVIDIA
NIXL ([`docs/PRIOR_ART.md`](../docs/PRIOR_ART.md)). `kvpace` has no driver for their interfaces, so a comparison on the
same hosts needs one of the following:

- a `kvpace` driver for the system's client API (the driver interface is in
  [`../kvpace/src/driver.h`](../kvpace/src/driver.h)), so that one measurement code drives both systems, which is the
  repository's method; or
- the system's own benchmark tool for the same operation (block puts and gets of the same size, same block count,
  same client threads), with both tools' output kept and the difference in measurement method stated next to the
  numbers.

Compare per block size: blocks per second, bytes per second, p50 and p99 latency of a block get, and server and client
CPU time per block. Those systems also move GPU memory directly, which arenakv does not; a comparison on host memory
covers only part of what they do, and must say so.

## 9. Keeping the results

- Copy every raw file and both environment records into `$RUN` unchanged, and add a `README.md` there that names the
  hosts' roles, the adapters, the link, the commit, and every command line used (the tools record their own options
  in their output as well).
- Replace the real interface addresses with the documentation address `192.0.2.10` (RFC 5737) in the recorded commands,
  as `run.py` does.
- Commit the run directory on its own branch. Statements about these numbers in the documentation follow
  [`CONTRIBUTING.md`](../CONTRIBUTING.md): each needs an entry in [`tools/claims.py`](tools/claims.py) that `make verify`
  evaluates. Until `run.py` and `verify.py` handle a two-host run, cite the run directory next to any number taken
  from it and keep such numbers out of the verified tables.

## 10. Troubleshooting

| Symptom | Cause | Action |
|---|---|---|
| `ibv_reg_mr` fails with `ENOMEM`, or a server or client fails at start | locked-memory limit | `ulimit -l unlimited` in the shell that starts it |
| `rdma_resolve_addr` or the connect fails | the address is not on the RDMA interface, or the GID is not populated | `ip -4 addr show dev IF`; `rdma link show`; for RoCE v2 the interface needs an IPv4 address |
| perftest is fast, rdmaduct much slower at small sizes | `wait=event` wake-ups, or the process on the other NUMA node | try `wait=poll`; check `taskset` and `--pin` against the adapter's NUMA node |
| retries or `RNR` errors in the counters | the receiver ran out of posted buffers, or packet loss on RoCE without flow control | `/sys/class/infiniband/DEV/ports/1/hw_counters/`; PFC or ECN on the link; `--depth` of `arenakvd` |
| throughput varies between repetitions by more than a few percent | other load, frequency scaling, a shared core, interrupts on the measured cores | section 2; move the adapter's interrupts to other cores of the same node |
