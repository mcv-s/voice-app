# iScribr performance implementation plan

Keep user choices and setup defaults intact. Make decisions by decoder capability, artifact, hardware and workload. Never silently switch to a different speech model. Preserve timestamps, real alignment, audio and the last committed result.

| Phase | Deliverable | Evidence required |
| --- | --- | --- |
| 1 | Isolated native Apple silicon job using pinned real speech, short and extended fixtures, cold and repeat runs, per-build JSON | Transcription succeeds, bounded word error, valid cue offsets and recovery, throughput, first output, peak memory and machine details |
| 2 | Overlap decoding with recognition through a bounded producer. Skip confidently silent spans with context and reuse sample storage | Quiet speech and delayed tracks survive, absolute timestamps and silent tail preserved, cancellation and retry at the last durable window |
| 3 | Probe provider availability on each native slice. Test CPU, Core ML compute units and Metal where supported, including notes. Fall back on unsupported hardware or pressure | Check provider registration and model compatibility, compare against CPU, preserve text, timing and background recovery |
| 4 | Add Core ML variants for Parakeet TDT v3 and Nemotron Unified with versioned, verified assets and shared decoder interfaces | Verify manifest, native decoding, timing and rollback. Preserve installed ONNX weights and single model identities |
| 5 | Tune live latency, short-file startup and sustained throughput separately. Adapt windows, preview cadence, model retention and memory use | Compare cold, warm, thermal and pressure traces, no dropped committed lines or unbounded allocations |
| 6 | Move local queue and library metadata to transactional SQLite WAL. Use indexed reads and search and incremental edits. Keep original media, cloud interchange and checkpoints compatible | Validate migrated data before activation, retain legacy backups, test rollback, corrupt input, interruption, deletion, undo, relaunch and concurrent edits |
| 7 | Evaluate Granite TurboCTC, X-ASR and Nemotron 3.5 streaming for compatibility, timing, licensing and cost | Record which artifacts can be reproduced and run, measured limits, and explicit reasons for deferral |

Run small deterministic checks on every branch push. Use the same fixture and runtime settings for before/after comparisons. Do not gate on absolute wall times on shared runners. Report the hardware, runtime and any fallback. Benchmark data must exclude user recordings and transcripts. Build unsigned targets or isolated ad hoc QA apps only. Keep release and production systems untouched.

Physical validation remains separate. Compare an older CPU-only phone, a Neural Engine phone and Apple silicon Mac on quiet speech, meetings with gaps, noisy interviews, multi-hour queues and foreground/background transitions. Inspect actual placement in Instruments, peak memory, energy, thermal state, UI stalls, interruption, free space and final save failures before promoting experimental choices.
