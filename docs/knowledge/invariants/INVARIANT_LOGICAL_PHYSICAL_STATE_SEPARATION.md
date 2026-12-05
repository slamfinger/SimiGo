# Invariant: Logical identity and physical compute state remain separate

> **历史范围说明（2026-11-05）**：本文中的 Logical Context State / Execution State / Physical KV / Resource / Protocol 分类来自 v5.0 基线。其分层思想可供参考，但术语及责任边界须与当前根 README 的 ES / IS / Backend 定义逐项对照；不得把旧 Physical KV 结论直接等同于 PALACE settlement。

**Status:** Core invariant  
**Current baseline:** v5.0 Core Architecture Baseline

## Statement

Logical Context State, Execution State, Physical KV State, Resource State, and Protocol/Stream State must not assume one another's ownership.

In particular:

- Session / Branch / Request identify logical work;
- Execution controls computation;
- Physical KV represents completed computation;
- Resource state governs physical residency;
- Protocol state represents the external interface.

Physical reuse may cross logical contexts when semantic compatibility and token-prefix conditions are satisfied.

## Why it holds

Conflating these states makes protocol identifiers, session identity, execution scheduling, or resource residency incorrectly determine physical reuse or lifecycle semantics.

The v5.0 architecture explicitly separates these domains and defines Physical KV as a compute result rather than conversation memory.

## Evidence

- `ES-IS-research:docs/research/archive/2026-09/CORE_ARCHITECTURE_BASELINE_V5_20260912.md`（原 `README_base.md`）, §2–§6 and §11
- `docs/decisions/V4_5_STABLE_FOUNDATION_BASELINE.md`
- `docs/lessons/AUDIT_SIMPLIFY_MIGRATION_LESSONS_2026-09-12.md`, §2

## Consequence if violated

A local implementation can accidentally make session continuity, request IDs, or protocol objects authoritative over physical cache reuse, producing false reuse or unnecessary rebuilds.

## Validation

Future changes touching Session, KV, Scheduler, Resource, or Protocol boundaries must preserve this separation and include evidence for any claimed change in ownership.
