# CopyAttach perf report

Log: /tmp/copyattach_debug.log
Dominant pid: 79498   Records: 971   Malformed: 0
Scope: the distributions below cover pid 79498 only; 20 record(s) in this window belong to other processes and are excluded (rows are stamped pid=, so the split is exact).

## Instrument validation

| gate | result | detail |
|---|---|---|
| G5_records_parse | PASS | 971 records parsed, 0 malformed in window (0 torn/interleaved), 0 torn before window (historical), 978 log lines |
| G5b_known_version | PASS | versions seen: [1] |
| G1_selfcheck | PASS | verdict=1 data=swift15_rust7_seen11_clk1_skew35us |
| G2_channel | PASS | probe writers seen: ['rust_probe', 'swift_probe'] |
| G6_clock_alignment | PASS | Rust minus Swift stamp delta 35.5 us |
| G3_overhead_bounded | PASS | 5 unconditional records for pid 79498 (expected <= 8 per launch) |
| G7_format_cost | PASS | 291 ns/record to format a trace record |
| G8_disabled_inert | PASS | disabled PerfSpan.start costs 0 ns/call |
| G4_clock | PASS | slope ratio 1.0000, R^2 1.000000 over 951 samples |

Verdict: **VALID**

## Latency distributions (microseconds)

| cat/name | n | p50 | p95 | p99 | max | mean |
|---|---|---|---|---|---|---|
| swift/popup.show | 5 | 2864 | 5383 | 5557 | 5600 | 3396 |
| swift/popup.visible_setup | 5 | 62 | 78 | 81 | 82 | 52 |
| swift/popup.reload | 38 | 7913 | 47116 | 51744 | 53914 | 12878 |
| swift/snapshot.decode | 38 | 390 | 801 | 844 | 854 | 431 |
| swift/search.end_to_end | 6 | 151554 | 218231 | 235485 | 239798 | 160316 |
| swift/search.filter | 6 | 63171 | 66432 | 66871 | 66981 | 58544 |
| swift/thumb.decode_total | 32 | 16248 | 28136 | 28196 | 28221 | 18648 |
| swift/thumb.ffi_read | 32 | 92 | 176 | 200 | 204 | 91 |
| swift/thumb.imageio | 32 | 764 | 1173 | 1246 | 1264 | 785 |
| swift/preview.open | 10 | 4851 | 11077 | 11475 | 11575 | 6302 |
| swift/preview.image_load | 40 | 13342 | 15209 | 18265 | 19793 | 13261 |
| swift/preview.load_full_text | 10 | 94 | 109 | 116 | 118 | 86 |
| swift/paste.menu_to_keystroke | 3 | 3543 | 10544 | 11166 | 11322 | 6116 |
| swift/undo.perform | 10 | 2032 | 14108 | 21822 | 23750 | 4148 |
| swift/popup.close | 5 | 6218 | 10072 | 10645 | 10788 | 5861 |
| rust/snapshot.pack | 48 | 138 | 266 | 355 | 394 | 145 |
| rust/search.query | 6 | 53161 | 56840 | 57262 | 57367 | 49024 |
| rust/thumb.load_db | 32 | 69 | 119 | 168 | 188 | 62 |
| rust/db.write | 14 | 880 | 1439 | 1455 | 1459 | 922 |
| rust/paste.prepare | 3 | 1 | 1 | 1 | 1 | 1 |
| rust/paste.load_text | 3 | 69 | 92 | 94 | 95 | 69 |
| rust/preview.decode | 39 | 11259 | 12766 | 14050 | 14734 | 11158 |
| swift/reload.wait | 71 | 3000177 | 3005030 | 3005035 | 3005039 | 2050657 |
| swift/snapshot.decode.format_preview | 48 | 32 | 56 | 57 | 57 | 33 |
| swift/snapshot.decode.strings | 48 | 259 | 519 | 590 | 594 | 290 |
| swift/thumb.queue_wait | 32 | 1 | 2260 | 2333 | 2362 | 671 |

## Derived chains (microseconds)

| chain | n | p50 | p95 | p99 | max |
|---|---|---|---|---|---|
| open->content_appear | 5 | 33926 | 77438 | 85328 | 87301 |
| nav.input->nav.applied | 50 | 13236 | 15501 | 16074 | 16199 |
| capture->ui_observed | 11 | 207 | 2495 | 4288 | 4737 |
| capture->list_published | 11 | 1472 | 3521 | 5004 | 5375 |

## Counters

- perfcheck/disabled_start_cost_ns: n=1 p50=0 max=0
- perfcheck/format_cost_ns: n=1 p50=291 max=291
- perfcheck/verdict: n=1 p50=1 max=1
- swift/thumb.cache_hit: n=71 p50=1 max=1
- swift/thumb.cache_miss: n=32 p50=1 max=1

## Scenario-split spans (microseconds)

| cat/name | scenario | n | p50 | p95 | max |
|---|---|---|---|---|---|
| rust/db.write | text | 14 | 880 | 1439 | 1459 |
| rust/paste.prepare | normal | 3 | 1 | 1 | 1 |
| rust/search.query | fts | 3 | 55260 | 57156 | 57367 |
| rust/search.query | like | 3 | 48771 | 52062 | 52428 |
| rust/snapshot.pack | bytes306016 | 1 | 67 | 67 | 67 |
| rust/snapshot.pack | bytes306038 | 1 | 153 | 153 | 153 |
| rust/snapshot.pack | bytes306060 | 1 | 167 | 167 | 167 |
| rust/snapshot.pack | bytes306082 | 1 | 161 | 161 | 161 |
| rust/snapshot.pack | bytes306104 | 1 | 117 | 117 | 117 |
| rust/snapshot.pack | bytes306126 | 1 | 250 | 250 | 250 |
| rust/snapshot.pack | bytes306140 | 10 | 81 | 85 | 85 |
| rust/snapshot.pack | bytes306148 | 1 | 184 | 184 | 184 |
| rust/snapshot.pack | bytes306170 | 1 | 246 | 246 | 246 |
| rust/snapshot.pack | bytes306192 | 1 | 274 | 274 | 274 |
| rust/snapshot.pack | bytes306216 | 1 | 155 | 155 | 155 |
| rust/snapshot.pack | bytes306240 | 1 | 165 | 165 | 165 |
| rust/snapshot.pack | bytes306264 | 27 | 138 | 279 | 394 |
| swift/preview.image_load | mini | 40 | 13342 | 15209 | 19793 |
| swift/search.end_to_end | ascii | 5 | 150618 | 153321 | 153529 |
| swift/search.end_to_end | cjk | 1 | 239798 | 239798 | 239798 |

## Latency budgets (p95 vs threshold)

| budget | p95 | threshold | status | n |
|---|---|---|---|---|
| hotkey -> popup content mounted | 77438 us | 150000 us | OK | 5 |
| popup open (show) | 5383 us | 100000 us | OK | 5 |
| popup open -> list data (empty start) | - | 500000 us | NOT MEASURED | 0 |
| list reload (request -> publish) | 47116 us | 100000 us | OK | 38 |
| search ascii (key -> results) | 153321 us | 120000 us | OVER | 5 |
| search cjk (key -> results) | 239798 us | 200000 us | OVER | 1 |
| arrow key -> selection applied | 15501 us | 30000 us | OK | 50 |
| thumbnail decode | 28136 us | 50000 us | OK | 32 |
| preview open | 11077 us | 150000 us | OK | 10 |
| preview full-text load | 109 us | 50000 us | OK | 10 |
| paste (menu -> keystroke) | 10544 us | 150000 us | OK | 3 |
| capture -> ui noticed | 2495 us | 300000 us | OK | 11 |
| capture -> list published (rendered) | 3521 us | 300000 us | OK | 11 |

JSON written to /tmp/ca-measure/analysis2.json
