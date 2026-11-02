# dartfx/qsv

[![Docker Image](https://img.shields.io/docker/v/dartfx/qsv?sort=semver&logo=docker&label=Docker%20Hub)](https://hub.docker.com/r/dartfx/qsv)
[![Docker Pulls](https://img.shields.io/docker/pulls/dartfx/qsv?logo=docker)](https://hub.docker.com/r/dartfx/qsv)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](https://opensource.org/licenses/MIT)

High-performance, multi-architecture (`linux/amd64` and `linux/arm64`) Docker distribution of [QSV](https://github.com/dathere/qsv), the blazing-fast tabular data-wrangling toolkit, bundling the **100% full feature set**.

---

## Why this image exists

Official prebuilt binaries for Linux distributed on GitHub omit major computational commands on ARM64 and Musl targets (Polars SQL engine, Luau embedded scripting, format conversions, geocoding, etc.).

`dartfx/qsv` compiles QSV from source with static linking, providing all 78 non-GUI commands across both `amd64` and `arm64`:

| Category | Commands Included |
| :--- | :--- |
| **Polars SQL Engine** | `sqlp`, `joinp`, `pivotp`, `scoresql` |
| **Embedded Scripting** | `luau` |
| **Format Conversions** | `to` (Parquet, XLSX, SQLite, ODS), `readstat`, `writestat` (SAS, SPSS, Stata) |
| **Geocoding & Spatial** | `geocode`, `geoconvert` |
| **Data Profiling & Viz**| `profile`, `viz`, `synthesize`, `sniff` |
| **Streaming Operations** | `count`, `dedup`, `search`, `slice`, `sort`, `validate`, `stats`, and 60+ more |

---

## Usage

### 1. Standalone CLI Tool

Run any `qsv` command against your local data files by mounting your current directory to `/data`:

```bash
# Count rows in a CSV file
docker run --rm -v $(pwd):/data dartfx/qsv count input.csv

# Run Polars SQL queries on CSV or Parquet files
docker run --rm -v $(pwd):/data dartfx/qsv sqlp input.csv "SELECT * FROM _t_1 WHERE score > 80"

# Convert CSV to Parquet
docker run --rm -v $(pwd):/data dartfx/qsv to parquet input.csv -o output.parquet
```

### 2. Multi-Stage Dockerfile Dependency

Copy the statically compiled binary into any existing base container (Alpine, Debian, Ubuntu, Distroless, or Scratch):

```dockerfile
FROM dartfx/qsv:latest AS qsv-source

FROM debian:bookworm-slim
COPY --from=qsv-source /usr/local/bin/qsv /usr/local/bin/qsv

ENTRYPOINT ["/usr/local/bin/qsv"]
```

---

## Multi-Architecture Support

* `linux/amd64`
* `linux/arm64` (Apple Silicon M-series, AWS Graviton, etc.)

---

## Contact & Maintenance

Maintained by **Data Artifex**  
Support: [support@dataartifex.org](mailto:support@dataartifex.org)  
GitHub: [https://github.com/dataartifex](https://github.com/dataartifex)
