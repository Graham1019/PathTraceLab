# Metal performance experiment

Release source `af3b194aa10ba14994135c72d30778ac1cc18ac4`. Fixed-workload seed 101. Each warmed group contains three fresh-process repeats. Wall times include startup, complete rendering and export.

| Scene | Pixels | CPU first, ms | Metal first, ms | CPU median / P95, ms | Metal median / P95, ms | Paired CPU / Metal wall, median | Batch 1 / 4 GPU, median |
|---|---:|---:|---:|---:|---:|---:|---:|
| lab | 48 × 36 | 8.265 | 51.607 | 7.499 / 7.653 | 47.113 / 50.881 | 0.159 | 0.862 |
| gallery | 640 × 480 | 707.016 | 182.347 | 703.438 / 709.531 | 183.247 / 186.851 | 3.872 | 0.989 |
| gallery | 1280 × 720 | 1876.459 | 409.814 | 1844.180 / 1885.543 | 402.766 / 411.487 | 4.635 | 0.993 |

Each A/B pair matched its PFM SHA-256. GPU ratios use the sum of completed trace-only command-buffer intervals for all eight samples. A ratio above one favors batch 4. The separate offscreen display probe has its own GPU timing in summary.json.

| 300 ms sampling budget | Seed | Actual spp | Actual sampling ms | Linear RGB RMSE |
|---|---:|---:|---:|---:|
| cpu | 101 | 500 | 300.38 | 0.007195 |
| metal | 101 | 376 | 300.05 | 0.008285 |
| metal | 211 | 393 | 300.32 | 0.007791 |
| cpu | 211 | 579 | 300.40 | 0.006694 |
| cpu | 307 | 628 | 300.40 | 0.006357 |
| metal | 307 | 385 | 300.18 | 0.007627 |

Timing boundaries, GPU availability and thermal observations appear in summary.json and device-history.json. Each command, exit code, metadata, artifact path, size and hash appears in rows.jsonl. Process observation records are in process-samples.jsonl.
