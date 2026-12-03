# CopyAttach perf report

Log: /tmp/copyattach_debug.log
Dominant pid: 83610   Records: 932   Malformed: 0
Scope: the distributions below cover pid 83610 only; 48 record(s) in this window belong to other processes and are excluded (rows are stamped pid=, so the split is exact).

## Instrument validation

| gate | result | detail |
|---|---|---|
| G5_records_parse | PASS | 932 records parsed, 0 malformed in window (0 torn/interleaved), 0 torn before window (historical), 933 log lines |
| G5b_known_version | PASS | versions seen: [1] |
| G1_selfcheck | PASS | verdict=1 data=swift15_rust7_seen11_clk1_skew41us |
| G2_channel | PASS | probe writers seen: ['rust_probe', 'swift_probe'] |
| G6_clock_alignment | PASS | Rust minus Swift stamp delta 41.7 us |
| G3_overhead_bounded | PASS | 5 unconditional records for pid 83610 (expected <= 8 per launch) |
| G7_format_cost | PASS | 282 ns/record to format a trace record |
| G8_disabled_inert | PASS | disabled PerfSpan.start costs 0 ns/call |
| G4_clock | PASS | slope ratio 1.0000, R^2 1.000000 over 884 samples |

Verdict: **VALID**

## Latency distributions (microseconds)

| cat/name | n | p50 | p95 | p99 | max | mean |
|---|---|---|---|---|---|---|
| swift/popup.show | 5 | 2292 | 5393 | 5859 | 5976 | 2951 |
| swift/popup.visible_setup | 5 | 64 | 130 | 140 | 143 | 68 |
| swift/popup.reload | 39 | 35391 | 47049 | 51391 | 53932 | 36445 |
| swift/snapshot.decode | 39 | 24290 | 45069 | 45694 | 46039 | 29447 |
| swift/search.end_to_end | 6 | 165515 | 223385 | 235872 | 238994 | 167677 |
| swift/search.filter | 6 | 59179 | 73209 | 75230 | 75735 | 56512 |
| swift/thumb.decode_total | 40 | 18124 | 26049 | 26367 | 26566 | 18427 |
| swift/thumb.ffi_read | 40 | 71 | 174 | 267 | 314 | 79 |
| swift/thumb.imageio | 40 | 659 | 1069 | 1284 | 1398 | 690 |
| swift/preview.open | 5 | 5188 | 13472 | 13995 | 14126 | 7795 |
| swift/preview.image_load | 20 | 13937 | 16662 | 25049 | 27146 | 13514 |
| swift/preview.load_full_text | 5 | 98 | 104 | 105 | 105 | 93 |
| swift/paste.menu_to_keystroke | 3 | 12002 | 61707 | 66125 | 67230 | 30179 |
| swift/undo.perform | 10 | 38402 | 39648 | 39762 | 39791 | 37338 |
| swift/popup.close | 5 | 10450 | 11323 | 11425 | 11451 | 9641 |
| rust/snapshot.pack | 49 | 171 | 323 | 352 | 368 | 193 |
| rust/search.query | 6 | 52903 | 64450 | 65959 | 66336 | 49977 |
| rust/thumb.load_db | 40 | 40 | 153 | 213 | 235 | 52 |
| rust/db.write | 15 | 1039 | 2818 | 3112 | 3186 | 1192 |
| rust/paste.prepare | 3 | 1 | 1 | 1 | 1 | 1 |
| rust/paste.load_text | 3 | 60 | 87 | 89 | 90 | 67 |
| rust/preview.decode | 19 | 11822 | 12804 | 14692 | 15164 | 11646 |
| swift/reload.wait | 61 | 1055375 | 3005031 | 3005035 | 3005035 | 1833530 |
| swift/snapshot.decode.format_preview | 49 | 26168 | 44022 | 44509 | 44937 | 30085 |
| swift/snapshot.decode.strings | 49 | 422 | 690 | 736 | 764 | 466 |
| swift/thumb.queue_wait | 40 | 1 | 2253 | 2555 | 2695 | 701 |

## Derived chains (microseconds)

| chain | n | p50 | p95 | p99 | max |
|---|---|---|---|---|---|
| open->content_appear | 5 | 30790 | 72090 | 79331 | 81142 |
| nav.input->nav.applied | 25 | 13531 | 15894 | 16314 | 16398 |
| capture->ui_observed | 12 | 174 | 234 | 247 | 251 |
| capture->list_published | 12 | 45051 | 46343 | 46678 | 46762 |

## Counters

- perfcheck/disabled_start_cost_ns: n=1 p50=0 max=0
- perfcheck/format_cost_ns: n=1 p50=282 max=282
- perfcheck/verdict: n=1 p50=1 max=1
- swift/thumb.cache_hit: n=56 p50=1 max=1
- swift/thumb.cache_miss: n=40 p50=1 max=1

## Scenario-split spans (microseconds)

| cat/name | scenario | n | p50 | p95 | max |
|---|---|---|---|---|---|
| rust/db.write | text | 15 | 1039 | 2818 | 3186 |
| rust/paste.prepare | normal | 3 | 1 | 1 | 1 |
| rust/search.query | fts | 3 | 54098 | 58321 | 58790 |
| rust/search.query | like | 3 | 45996 | 64302 | 66336 |
| rust/snapshot.pack | bytes737434 | 10 | 124 | 150 | 155 |
| rust/snapshot.pack | bytes737523 | 1 | 286 | 286 | 286 |
| rust/snapshot.pack | bytes737524 | 1 | 261 | 261 | 261 |
| rust/snapshot.pack | bytes737555 | 1 | 182 | 182 | 182 |
| rust/snapshot.pack | bytes737584 | 1 | 280 | 280 | 280 |
| rust/snapshot.pack | bytes737586 | 27 | 171 | 305 | 368 |
| rust/snapshot.pack | bytes737616 | 1 | 191 | 191 | 191 |
| rust/snapshot.pack | bytes737623 | 1 | 331 | 331 | 331 |
| rust/snapshot.pack | bytes737724 | 1 | 259 | 259 | 259 |
| rust/snapshot.pack | bytes737847 | 1 | 334 | 334 | 334 |
| rust/snapshot.pack | bytes737871 | 1 | 269 | 269 | 269 |
| rust/snapshot.pack | bytes737903 | 1 | 302 | 302 | 302 |
| rust/snapshot.pack | bytes738029 | 1 | 206 | 206 | 206 |
| rust/snapshot.pack | bytes738065 | 1 | 76 | 76 | 76 |
| swift/preview.image_load | mini | 20 | 13937 | 16662 | 27146 |
| swift/search.end_to_end | ascii | 5 | 158238 | 175806 | 176559 |
| swift/search.end_to_end | cjk | 1 | 238994 | 238994 | 238994 |

## Latency budgets (p95 vs threshold)

| budget | p95 | threshold | status | n |
|---|---|---|---|---|
| hotkey -> popup content mounted | 72090 us | 150000 us | OK | 5 |
| popup open (show) | 5393 us | 100000 us | OK | 5 |
| popup open -> list data (empty start) | - | 500000 us | NOT MEASURED | 0 |
| list reload (request -> publish) | 47049 us | 100000 us | OK | 39 |
| search ascii (key -> results) | 175806 us | 120000 us | OVER | 5 |
| search cjk (key -> results) | 238994 us | 200000 us | OVER | 1 |
| arrow key -> selection applied | 15894 us | 30000 us | OK | 25 |
| thumbnail decode | 26049 us | 50000 us | OK | 40 |
| preview open | 13472 us | 150000 us | OK | 5 |
| preview full-text load | 104 us | 50000 us | OK | 5 |
| paste (menu -> keystroke) | 61707 us | 150000 us | OK | 3 |
| capture -> ui noticed | 234 us | 300000 us | OK | 12 |
| capture -> list published (rendered) | 46343 us | 300000 us | OK | 12 |

JSON written to /tmp/ca-measure/analysis3.json
