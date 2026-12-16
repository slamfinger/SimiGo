# Invariant: Core architecture requires evidence

> **历史范围说明（2026-11-05）**：本文是 v5.0 Core Architecture 阶段的证据晋升原则记录。可作为研究方法参考，不是当前 VeriCarry ES / IS 架构的独立验收结果。

**Status:** Core invariant  
**Current baseline:** v5.0 Core Architecture Baseline

## Statement

An implementation experience becomes a core architectural invariant only after testing, real-device verification, and sustained evidence demonstrate that it is a necessary condition of architectural correctness.

A bug fix, benchmark optimum, version-specific parameter, or temporary workaround is not automatically an invariant.

## Evidence

The v5.0 architecture defines an explicit promotion path:

`Engineering problem → Lesson → Experiment/Test → Benchmark/Evidence → ADR → long-term necessity → Core Invariant`

It also explicitly excludes one-off bugs, model-specific compatibility code, version-specific thresholds, scheduler algorithms, trace fields, benchmark-optimal parameters, and temporary upstream workarounds from the core architecture.

## Consequence

The Core Architecture should become smaller and more stable as evidence accumulates, not grow with every experiment.

## Traceability

- `ES-IS-research:docs/research/archive/2026-09/CORE_ARCHITECTURE_BASELINE_V5_20260912.md`（原 `README_base.md`）, §12–§13
- `ES-IS-research:docs/research/experiments/README.md`
- `docs/decisions/README.md`
