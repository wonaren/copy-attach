# CopyAttach perf report

Log: /tmp/copyattach_debug.log
Dominant pid: 87050   Records: 150   Malformed: 0
Measurement window: wall >= 1796306364144

## Instrument validation

| gate | result | detail |
|---|---|---|
| G5_records_parse | PASS | 258 records parsed, 0 malformed in window (0 torn/interleaved), 0 torn before window (historical), 258 log lines |
| G5b_known_version | PASS | versions seen: [1] |
| G1_selfcheck | PASS | verdict=1 data=swift15_rust7_seen11_clk1_skew58us |
| G2_channel | PASS | probe writers seen: ['rust_probe', 'swift_probe'] |
| G6_clock_alignment | PASS | Rust minus Swift stamp delta 58.7 us |
| G3_overhead_bounded | PASS | 5 unconditional records for pid 87050 (expected <= 8 per launch) |
| G7_format_cost | PASS | 305 ns/record to format a trace record |
| G8_disabled_inert | PASS | disabled PerfSpan.start costs 0 ns/call |
| G4_clock | PASS | slope ratio 1.0000, R^2 1.000000 over 258 samples |

Verdict: **VALID**

## Latency distributions (microseconds)

| cat/name | n | p50 | p95 | p99 | max | mean |
|---|---|---|---|---|---|---|
| swift/popup.reload | 12 | 1038 | 1473 | 1489 | 1493 | 1058 |
| swift/snapshot.decode | 12 | 532 | 841 | 850 | 852 | 559 |
| rust/snapshot.pack | 12 | 187 | 241 | 247 | 249 | 186 |
| rust/db.write | 12 | 984 | 13616 | 25612 | 28611 | 3267 |
| swift/reload.wait | 14 | 1044645 | 3003463 | 3004721 | 3005035 | 1463952 |
| swift/snapshot.decode.format_preview | 12 | 38 | 63 | 66 | 67 | 36 |
| swift/snapshot.decode.strings | 12 | 316 | 511 | 525 | 529 | 329 |

## Derived chains (microseconds)

| chain | n | p50 | p95 | p99 | max |
|---|---|---|---|---|---|
| open->content_appear | 0 | - | - | - | - |
| nav.input->nav.applied | 8 | 6629 | 8892 | 9120 | 9177 |
| capture->ui_observed | 12 | 175 | 265 | 333 | 350 |
| capture->list_published | 12 | 1215 | 1666 | 1762 | 1786 |

## Counters


## Scenario-split spans (microseconds)

| cat/name | scenario | n | p50 | p95 | max |
|---|---|---|---|---|---|
| rust/db.write | text | 12 | 984 | 13616 | 28611 |
| rust/snapshot.pack | bytes306069 | 1 | 186 | 186 | 186 |
| rust/snapshot.pack | bytes306122 | 1 | 188 | 188 | 188 |
| rust/snapshot.pack | bytes306175 | 1 | 161 | 161 | 161 |
| rust/snapshot.pack | bytes306228 | 1 | 189 | 189 | 189 |
| rust/snapshot.pack | bytes306281 | 1 | 249 | 249 | 249 |
| rust/snapshot.pack | bytes306334 | 1 | 218 | 218 | 218 |
| rust/snapshot.pack | bytes306387 | 1 | 94 | 94 | 94 |
| rust/snapshot.pack | bytes306440 | 1 | 235 | 235 | 235 |
| rust/snapshot.pack | bytes306493 | 1 | 225 | 225 | 225 |
| rust/snapshot.pack | bytes306548 | 1 | 166 | 166 | 166 |
| rust/snapshot.pack | bytes306603 | 1 | 185 | 185 | 185 |
| rust/snapshot.pack | bytes306658 | 1 | 137 | 137 | 137 |

## Latency budgets (p95 vs threshold)

| budget | p95 | threshold | status | n |
|---|---|---|---|---|
| hotkey -> popup content mounted | - | 150000 us | NOT MEASURED | 0 |
| popup open (show) | - | 100000 us | NOT MEASURED | 0 |
| popup open -> list data (empty start) | - | 500000 us | NOT MEASURED | 0 |
| list reload (request -> publish) | 1473 us | 100000 us | OK | 12 |
| search ascii (key -> results) | - | 120000 us | NOT MEASURED | 0 |
| search cjk (key -> results) | - | 200000 us | NOT MEASURED | 0 |
| arrow key -> selection applied | 8892 us | 30000 us | OK | 8 |
| thumbnail decode | - | 50000 us | NOT MEASURED | 0 |
| preview open | - | 150000 us | NOT MEASURED | 0 |
| preview full-text load | - | 50000 us | NOT MEASURED | 0 |
| paste (menu -> keystroke) | - | 150000 us | NOT MEASURED | 0 |
| capture -> ui noticed | 265 us | 300000 us | OK | 12 |
| capture -> list published (rendered) | 1666 us | 300000 us | OK | 12 |

