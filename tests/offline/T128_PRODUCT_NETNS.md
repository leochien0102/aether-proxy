# T16.128 real controller + native integration (local Debian only)

## Run

From the repository root, with already-built, local binaries of matching ABI/architecture:

```sh
UCODE=/absolute/path/to/ucode \
TCP_REVOKE_GUARD=/absolute/path/to/aetherproxy_guard.so \
XRAY=/absolute/path/to/stock/xray \
python3 tests/offline/t128_product_netns.py
```

No `TCP_OBSERVE_HARNESS` is needed. The existing `t128_stock_netns.py` harness mode remains unchanged by default. Its only extensions are optional named RST checks and atomic old-table replacement for rollback.

Dependencies:
- Linux/Debian with user + network namespaces, single-UID root mapping, nsfs `NS_GET_USERNS`, veth, nft TPROXY/socket matching, TCP inet_diag/SOCKOPT/SOCK_DESTROY and appropriate namespace capabilities.
- Python 3 with `os.pidfd_open()` and `signal.pidfd_send_signal()` (Python 3.9+ on supported Linux).
- Local `unshare`, `nsenter`, `ip` (iproute2), `nft`, `ss` with `--inet-sockopt`.
- Local ucode with `fs` and `uloop`, its matching runtime libraries, and the real compiled guard `.so` exporting `tcp_track`, `tcp_forget`, `tcp_capture`, `tcp_release`, `tcp_commit`.
- Caller-supplied stock Xray. No binary downloads, package installation, SSH, devices or release actions.

No sudo/host-network fallback exists. Unsupported isolation, permissions, kernel capabilities or ACK results fail the test. Native `.so` loading, Xray startup and all socket/network activity occur only after new user/netns checks. Initial host-side work is limited to reading/hashing local files and spawning `unshare`.

## Staging only

To inspect exactly what will be executed (does not load the `.so` or run networking):

```sh
TCP_REVOKE_GUARD=/absolute/path/to/aetherproxy_guard.so \
python3 tests/offline/t128_product_netns.py --stage /tmp/t128-product-stage
```

The destination must not already exist. `worker.uc` is internally launched using a private inherited FIFO, not a standalone PID/host/tuple CLI. `manifest.json` lists original product source hashes and the guard hash. Actual product modules are copied with **absolute import-path rewrites only**; reserved-address/port constants and policy/controller logic are not patched. The unused default logger throws if accidentally invoked; all controller results go through its real report callback. The native backend is the real imported `.so`, not a mock or index-submission harness.

Read/write-only staging regressions (no ucode/Xray/netns/root needed):

```sh
python3 -m unittest discover -s tests/offline -p test_t128_product_staging.py -v
```

## Fixture and assertions

The new driver reuses the existing `Lab`, independent client echo/RST actor, read-only Python diag, ss and echo server. It does not change the legacy script's default destinations. This mode uses `203.0.114.19–21:443` in the empty isolated namespace because the real product correctly excludes documentation-reserved `203.0.113/24`. No external interface/default route exists in the server netns; nothing is sent to those addresses outside the lab. Actual sources remain A=`10.77.0.2`, B=`10.77.0.3`; the effective context uses interface `r`, actual source policies and the actual target ports from native observations.

The policy context is the observed-tuple projection: old A/B proxy, new A direct/not-proxied and B proxy. The isolated nft fixture additionally rejects new A attempts for a deterministic rejection oracle; this is not a claim that its complete ruleset is the production nft renderer's output.

The ucode worker launches Xray as its own direct `uloop.process` child and immediately calls actual `controller.track()`. Parent and child generations/namespaces are checked, executable identities are checked by the driver after readiness, and cleanup is restricted to the recorded child generation with a pidfd fallback. A private child record supports cleanup if startup fails; it never authorizes capture or reconstructs an owner.

Sequential scenarios in one self-created fixture:
1. **Failed reload**: prepare real controller, install tightened nft policy, inject a later transaction failure, atomically restore exact old nft text, finish(false). Require no controller native result, unchanged four managed full sockid/inode/cookie identities, and all six bidirectional echoes.
2. **Successful reload**: prepare, commit tightened nft policy, verify rejection of new A flows and old-flow liveness, finish(true). Require three real positive kernel ACKs, three A `ECONNRESET`, B + direct + explicit bidirectional echo, exact removal of A identities and retention of B.
3. **Normal-stop revoke stage**: remove nft table/policy rule/route and verify absence, call actual controller.stop(true). Require one real positive ACK and B `ECONNRESET`; direct and explicit remain bidirectionally usable, all four original transparent identities are absent, and the same Xray is **still alive**. Only after this oracle does cleanup terminate the fixture child.

Overall `PASS` is emitted only after fixture cleanup completes. Per-scenario JSONL events include real controller reports and independent observations. EOF, timeout, gone/unsupported/partial/uncertain or missing ACKs never count as success.

## Evidence boundary

This is **real tcp_revoke.uc + real native binding integration**, not complete daemon/supervisor/reload E2E. The Python coordinator supplies the successful/failed transaction outcome and performs the actual lab nft changes; the failed outcome is deliberately injected after nft replacement. Stop deliberately pauses before child termination so ordinary Xray shutdown cannot impersonate native socket destruction. This test cannot prove router-kernel support, complete daemon rollback/state-file behavior, or production-scale latency.

Implementation handed to Lead for execution. This file does not claim compilation, syntax checks, unit-test counts or netns PASS results were obtained by the file-only author.
