// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The engine and its bounds (section 5.2 of the plan, and C4 of
//! `docs/plans/reagents.md`).
//!
//! **Configuration** (`config`) names every switch it depends on: the
//! component model and its base async on (`wasm_component_model_async`,
//! with the concurrency support it needs), and every other part of the
//! component model's async and its newer features off by name: stackful
//! async, the further async builtins, threading, error contexts, GC, maps,
//! 64-bit memories, fixed-length lists and the name annotations; and
//! compact imports. Epoch interruption and wide arithmetic are on; GC,
//! threads, memory64 and custom page sizes are off by name, the last so
//! every memory's pages are 64 KiB, as the store's memory bound counts
//! them (`crate::imports::Guest`). Threads stay off whatever is built in:
//! a runner gives a guest no second thread, and a wait on a shared memory
//! parks the thread it runs on in Wasmtime's own code, where no epoch
//! reaches it, so no budget could end it. Fuel is off, since epochs bound
//! the wall clock the contract states; hostcall fuel bounds each crossing
//! instead (below).
//! Cranelift compiles at `OptLevel::None`, on one thread of the runner's
//! own (`Compiler`), with no parallel compilation. Backtraces are off, so
//! no error carries a guest's own function names. `tests/engine.rs`
//! asserts each switch.
//!
//! **A reagent's bytes** are compiled in memory, on the compile thread,
//! only after they hash to their digest. The engine's configuration is
//! what refuses each refused feature; a compile it refuses is classified
//! there, after it, in `Prima.ReagentFeatures`'s order (`classify`):
//! valid with the refused features off, the failure is the engine's own,
//! "Reagent compilation failed: ..."; otherwise valid with the
//! validator's defaults it uses a refused feature, and invalid it is no
//! WebAssembly, each in Prima's sentence
//! (`tests/fixtures/reagent_features.json`). Nothing validates on the
//! runner's own thread, so an attempt's budget, its lease and both
//! channels run on whatever the compile thread is doing. A compile is
//! kept for 15 minutes by digest, and leaves when they pass; beside it is
//! kept how many core memories the bytes define (`defined_memories`).
//!
//! **A run** of a reagent whose bytes define more memories than one more
//! than the libraries its assignment says CYFR verified in it is refused
//! before anything else, in its sentence (`words::memories_past_libraries`).
//! Otherwise it calls the function its call document names
//! (`crate::boundary`): its arguments are built from the document's JSON
//! within the run's host budget (`crate::budget::HOST_BUDGET_BYTES`),
//! counting the document, the built values, Wasmtime's copy of them and a
//! decode; the document is let go before the call, and the built values,
//! which the call borrows while it lasts, are held as a room of the run's
//! budget, so the posts the run makes reserve what is left. The run has
//! one store, its limits the one authority over its memories, tables and
//! instances (`crate::imports::Guest`): a refused growth answers the guest
//! -1, and an instantiation the store refuses reads "Reagent
//! instantiation failed: " and the engine's words, as any other
//! instantiation failure does. The store sets its hostcall fuel
//! (`crate::budget::FUEL_BYTES`), which bounds what one crossing from the
//! guest may make the host allocate and what the lift of the function's
//! result may, its handle cap and its concurrent table's capacity
//! (`crate::imports::MAX_HANDLES`, `MAX_PENDING`). The function is called
//! in the store's event loop (`run_concurrent`), so its imports' futures
//! run together; it yields at every epoch tick (10 ms), so whoever awaits
//! it may stop waiting and drop it, its store with it. Its result, the
//! reagent's own whatever its type says, completes the run, written in its
//! JSON form. A trap reads "Reagent call failed for <function>: " and
//! the trap's own text. When the store refused one of the run's memories a
//! growth past the node's `max_memory_bytes`, which bounds them all
//! together, before the trap, a sentence follows
//! saying so, and that the reagent most likely ran out of memory (an
//! allocator that cannot grow usually traps): the store knows of the
//! refusal, never why the guest trapped, so a reagent that handled the -1
//! and later trapped for another reason reads with that sentence too.

use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use sha2::Digest as _;
use wasmtime::component::{Component, HasSelf, Linker, Val};
use wasmtime::wasmparser::{Parser, Payload, Validator, WasmFeatures};
use wasmtime::{Config, OptLevel, Store, Trap};
use zeroize::Zeroizing;

use crate::budget;
use crate::imports::{Ended, Guest, MAX_HANDLES, MAX_PENDING, Run, bindings};
use crate::wire::STACK_BYTES;
use crate::words;

/// How often the engine's epoch ticks: a running call yields at each.
pub const EPOCH_TICK: Duration = Duration::from_millis(10);

/// How long a compile is kept, from its compile.
pub const KEPT_FOR: Duration = Duration::from_secs(15 * 60);

/// The stack of the compile thread.
const COMPILE_STACK_BYTES: usize = 8 * 1024 * 1024;

/// The features a reagent may not use, by wasmparser's names
/// (`Prima.ReagentFeatures.refused/0`).
pub const REFUSED: [(&str, WasmFeatures); 13] = [
    ("cm-async-stackful", WasmFeatures::CM_ASYNC_STACKFUL),
    (
        "cm-more-async-builtins",
        WasmFeatures::CM_MORE_ASYNC_BUILTINS,
    ),
    ("cm-error-context", WasmFeatures::CM_ERROR_CONTEXT),
    ("cm-threading", WasmFeatures::CM_THREADING),
    ("gc", WasmFeatures::GC),
    ("gc-types", WasmFeatures::GC_TYPES),
    ("exceptions", WasmFeatures::EXCEPTIONS),
    ("legacy-exceptions", WasmFeatures::LEGACY_EXCEPTIONS),
    ("threads", WasmFeatures::THREADS),
    ("memory64", WasmFeatures::MEMORY64),
    ("cm-map", WasmFeatures::CM_MAP),
    ("cm-implements", WasmFeatures::CM_IMPLEMENTS),
    ("compact-imports", WasmFeatures::COMPACT_IMPORTS),
];

/// The most bytes a result's JSON text may take: a close's room, which the
/// close measures again exactly as it seals (`crate::host::MAX_BODY_BYTES`).
pub const OUTPUT_ROOM: usize = crate::host::MAX_BODY_BYTES;

/// Why a run gave no output.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Failure {
    /// The engine refused it: its instantiation or its call, in a sentence.
    Refused(String),
    /// One of its imports ended it, in this sentence.
    Ended(String),
}

/// The classifier's refusal of a reagent's bytes.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Unadmitted {
    /// Valid only with a feature the runtime refuses.
    FeatureRefused,
    /// Not valid WebAssembly with any feature the validator knows.
    Invalid,
}

/// Classify `bytes` in Prima's order: admitted, or why not.
pub fn classify(bytes: &[u8]) -> Result<(), Unadmitted> {
    let refused = REFUSED
        .iter()
        .fold(WasmFeatures::empty(), |all, (_name, feature)| {
            all | *feature
        });
    if Validator::new_with_features(WasmFeatures::default() - refused)
        .validate_all(bytes)
        .is_ok()
    {
        return Ok(());
    }
    if Validator::new_with_features(WasmFeatures::default())
        .validate_all(bytes)
        .is_ok()
    {
        Err(Unadmitted::FeatureRefused)
    } else {
        Err(Unadmitted::Invalid)
    }
}

/// The sentence of a refusal of the reagent of `digest`
/// (`Prima.Refusal`'s, held to `tests/fixtures/reagent_features.json`).
pub fn unadmitted(refusal: Unadmitted, digest: &str) -> String {
    match refusal {
        Unadmitted::FeatureRefused => format!(
            "The reagent {digest} uses a WebAssembly feature this runtime does not admit: \
             the component model's async extensions, maps or implements, GC, exception \
             handling, threads, 64-bit memories or compact imports."
        ),
        Unadmitted::Invalid => format!("The reagent {digest} is not valid WebAssembly."),
    }
}

/// `bytes`' digest as an assignment names one: `sha256:` and 64 lowercase
/// hexadecimal digits.
pub fn digest(bytes: &[u8]) -> String {
    format!("sha256:{}", crate::wire::hex(&sha2::Sha256::digest(bytes)))
}

/// A reagent's compile, and what the runner read of its bytes beside it.
#[derive(Clone)]
pub struct Compiled {
    component: Component,
    /// How many core memories its bytes define (`defined_memories`).
    memories: usize,
}

/// How many core memories `bytes`, a component, define: every memory
/// section's count, in every core module nested anywhere in it. An
/// imported memory is not defined, and a module instantiated twice is
/// counted once: the store's count of memories bounds what instantiation
/// makes (`crate::imports::Guest`).
fn defined_memories(bytes: &[u8]) -> wasmtime::wasmparser::Result<usize> {
    let mut memories = 0;
    for payload in Parser::new(0).parse_all(bytes) {
        if let Payload::MemorySection(section) = payload? {
            memories += section.count() as usize;
        }
    }
    Ok(memories)
}

/// The engine every run of a runner shares: its configuration, its one
/// linker, its compile thread and the compiles it keeps.
pub struct Engine {
    engine: wasmtime::Engine,
    linker: Linker<Guest>,
    compiler: Compiler,
    kept: Arc<Mutex<HashMap<String, (Compiled, u64)>>>,
    compiles: std::sync::atomic::AtomicU64,
    /// Each digest whose bytes are being fetched or compiled, by the one
    /// attempt doing so; the others wait for its compile.
    fetching: Mutex<HashMap<String, std::sync::Weak<tokio::sync::Mutex<()>>>>,
}

impl Engine {
    /// The engine, with its epoch ticking on a thread of its own from now
    /// on.
    pub fn new() -> wasmtime::Result<Arc<Engine>> {
        let engine = wasmtime::Engine::new(&config())?;
        let mut linker = Linker::new(&engine);
        wasmtime_wasi::p2::add_to_linker_async(&mut linker)?;
        bindings::Reagent::add_to_linker::<_, HasSelf<_>>(&mut linker, |guest| guest)?;
        let ticker = engine.clone();
        std::thread::Builder::new()
            .name("epoch".to_owned())
            .spawn(move || {
                loop {
                    std::thread::sleep(EPOCH_TICK);
                    ticker.increment_epoch();
                }
            })?;
        let compiler = Compiler::start(engine.clone())?;
        Ok(Arc::new(Engine {
            engine,
            linker,
            compiler,
            kept: Arc::new(Mutex::new(HashMap::new())),
            compiles: std::sync::atomic::AtomicU64::new(0),
            fetching: Mutex::new(HashMap::new()),
        }))
    }

    /// How many compiles the engine holds.
    pub fn kept_count(&self) -> usize {
        self.kept.lock().expect("the kept compiles").len()
    }

    /// Wait until no other attempt fetches or compiles `digest`, and hold
    /// that turn until the guard is dropped: N attempts of one new digest
    /// make one fetch and one compile, the rest finding it kept. An attempt
    /// stopped while it holds the turn gives it up as it is dropped.
    pub async fn turn(&self, digest: &str) -> tokio::sync::OwnedMutexGuard<()> {
        let turn = {
            let mut fetching = self.fetching.lock().expect("the digests fetched");
            fetching.retain(|_digest, turn| turn.strong_count() > 0);
            match fetching.get(digest).and_then(std::sync::Weak::upgrade) {
                Some(turn) => turn,
                None => {
                    let turn = Arc::new(tokio::sync::Mutex::new(()));
                    fetching.insert(digest.to_owned(), Arc::downgrade(&turn));
                    turn
                }
            }
        };
        turn.lock_owned().await
    }

    /// The compile kept for `digest`, if one is.
    pub fn kept(&self, digest: &str) -> Option<Compiled> {
        let kept = self.kept.lock().expect("the kept compiles");
        kept.get(digest)
            .map(|(compiled, _compile)| compiled.clone())
    }

    /// Compile `bytes`, which hash to `digest`, on the compile thread, and
    /// keep the compile with the memories they define; or the sentence why
    /// not, a refused compile classified there. A caller that stops waiting
    /// leaves the compile to run out on its thread.
    pub async fn compile(&self, digest: &str, bytes: Vec<u8>) -> Result<Compiled, String> {
        let compiled = self.compiler.compile(digest, bytes).await?;
        // Each compile is one entry, and its own timer removes it when its
        // time passes, whether or not the runner looks it up again: a
        // compile of the same digest after it is another entry and timer.
        let compile = self
            .compiles
            .fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        self.kept
            .lock()
            .expect("the kept compiles")
            .insert(digest.to_owned(), (compiled.clone(), compile));
        let kept = Arc::downgrade(&self.kept);
        let digest = digest.to_owned();
        let until = tokio::time::Instant::now() + KEPT_FOR;
        tokio::spawn(async move {
            tokio::time::sleep_until(until).await;
            if let Some(kept) = kept.upgrade() {
                let mut kept = kept.lock().expect("the kept compiles");
                if kept
                    .get(&digest)
                    .is_some_and(|(_compiled, at)| *at == compile)
                {
                    kept.remove(&digest);
                }
            }
        });
        Ok(compiled)
    }

    /// Run the function of `compiled` that `input`, the call document,
    /// names, under `run`, with the document's arguments: the result's JSON
    /// text, cleared when it is dropped as the result's values are once it
    /// is written, or why it gave none.
    pub async fn run(
        &self,
        compiled: &Compiled,
        run: Arc<Run>,
        input: Zeroizing<Vec<u8>>,
    ) -> Result<Zeroizing<String>, Failure> {
        // The run's store holds one memory more than the libraries CYFR
        // verified in the reagent: bytes that define more are refused
        // before anything of them is instantiated. Fewer run.
        if compiled.memories > 1 + run.libraries {
            return Err(Failure::Refused(words::memories_past_libraries(
                &run.entry_ref,
                compiled.memories,
                run.libraries,
            )));
        }
        let component = &compiled.component;
        let function = crate::boundary::function_name(&input).map_err(refused)?;
        let export = crate::boundary::find(&self.engine, component, &function).map_err(refused)?;
        let arguments = crate::boundary::arguments(&export, &input, budget::HOST_BUDGET_BYTES)
            .map_err(refused)?;
        drop(input);
        // The call borrows its arguments while it lasts: what the boundary
        // counted them to hold built is a room of the run's, and its posts
        // reserve what is left.
        let _arguments = run
            .budget
            .room(arguments.built)
            .map_err(|_| Failure::Refused(words::arguments_past_budget()))?;
        let mut store = Store::new(&self.engine, Guest::new(run));
        store.limiter(|guest| guest.limiter());
        store.set_epoch_deadline(1);
        store.epoch_deadline_async_yield_and_update(1);
        store.set_hostcall_fuel(budget::FUEL_BYTES as usize);
        store.set_max_component_handles(MAX_HANDLES);
        if let Some(table) = store.concurrent_resource_table() {
            table.set_max_capacity(MAX_PENDING);
        }
        let instance = self
            .linker
            .instantiate_async(&mut store, component)
            .await
            .map_err(not_instantiated)?;
        let func = instance
            .get_func(&mut store, export.index)
            .ok_or_else(|| Failure::Refused(words::no_function(&function)))?;
        let mut args = arguments.values;
        let mut results = vec![Val::Bool(false); export.ty.results().len()];
        let called = store
            .run_concurrent(async |accessor| {
                func.call_concurrent(accessor, &args, &mut results).await
            })
            .await
            .and_then(|called| called);
        // The runner's own built values are wiped once the call is over;
        // Wasmtime's copy of them is its own (`crate::imports`, what is
        // wiped).
        wipe(&mut args);
        if let Err(error) = called {
            let guest = store.data();
            let refused = guest
                .memory_refused()
                .then_some(guest.run().limits.max_memory_bytes);
            return Err(failed(&function, &error, refused));
        }
        drop(store);
        let output = crate::boundary::result(&export, &results, OUTPUT_ROOM).map(Zeroizing::new);
        wipe(&mut results);
        output.map_err(refused)
    }
}

/// Wipe every string and byte of `values` in place.
fn wipe(values: &mut [Val]) {
    use zeroize::Zeroize as _;
    for value in values {
        match value {
            Val::String(text) => text.zeroize(),
            Val::U8(byte) => *byte = 0,
            Val::List(items) | Val::Tuple(items) => wipe(items),
            Val::Record(fields) => {
                for (_, value) in fields {
                    wipe(std::slice::from_mut(value));
                }
            }
            Val::Variant(_, Some(payload))
            | Val::Option(Some(payload))
            | Val::Result(Ok(Some(payload)) | Err(Some(payload))) => {
                wipe(std::slice::from_mut(payload.as_mut()));
            }
            _ => {}
        }
    }
}

/// A call refused at the JSON boundary, in its sentence.
fn refused(fault: crate::boundary::Fault) -> Failure {
    Failure::Refused(fault.sentence)
}

/// The engine's configuration: what compiles and what the engine itself
/// refuses, every switch the runner depends on named.
pub fn config() -> Config {
    let mut config = Config::new();
    config
        .wasm_component_model(true)
        .concurrency_support(true)
        .wasm_component_model_async(true)
        .wasm_component_model_async_stackful(false)
        .wasm_component_model_more_async_builtins(false)
        .wasm_component_model_threading(false)
        .wasm_component_model_error_context(false)
        .wasm_component_model_gc(false)
        .wasm_component_model_map(false)
        .wasm_component_model_memory64(false)
        .wasm_component_model_fixed_length_lists(false)
        .wasm_component_model_implements(false)
        .wasm_component_model_canonical_names(false)
        .wasm_component_model_accessors(false)
        .wasm_compact_imports(false)
        .epoch_interruption(true)
        .wasm_wide_arithmetic(true)
        .wasm_gc(false)
        .wasm_features(WasmFeatures::THREADS, false)
        .wasm_memory64(false)
        .wasm_custom_page_sizes(false)
        .consume_fuel(false)
        .cranelift_opt_level(OptLevel::None)
        .wasm_backtrace_max_frames(None)
        .async_stack_size(STACK_BYTES);
    config
}

/// A call's failure: an import's end, a trap, or the engine's words. A
/// trap after the store refused the run's memory a growth past the node's
/// `refused` bytes says so beside the trap; a crossing past the run's
/// hostcall fuel says that.
fn failed(function: &str, error: &wasmtime::Error, refused: Option<u64>) -> Failure {
    if let Some(ended) = error.downcast_ref::<Ended>() {
        return Failure::Ended(ended.0.clone());
    }
    if let Some(trap) = error.downcast_ref::<Trap>() {
        let sentence = words::call_failed(function, &trap.to_string());
        return Failure::Refused(match (trap, refused) {
            (Trap::HostcallFuelExhausted, _) => {
                words::crossing_past_fuel(&sentence, budget::FUEL_BYTES)
            }
            (_, Some(limit)) => words::out_of_memory(&sentence, limit),
            (_, None) => sentence,
        });
    }
    Failure::Refused(words::call_failed(function, &format!("{error:#}")))
}

fn not_instantiated(error: wasmtime::Error) -> Failure {
    Failure::Refused(words::not_instantiated(&format!("{error:#}")))
}

/// The runner's one compile thread.
struct Compiler {
    jobs: std::sync::mpsc::Sender<Job>,
}

/// One compile: the reagent's digest and bytes, and where its compile
/// or sentence goes.
type Job = (
    String,
    Vec<u8>,
    tokio::sync::oneshot::Sender<Result<Compiled, String>>,
);

impl Compiler {
    fn start(engine: wasmtime::Engine) -> std::io::Result<Compiler> {
        let (jobs, queue) = std::sync::mpsc::channel::<Job>();
        std::thread::Builder::new()
            .name("compile".to_owned())
            .stack_size(COMPILE_STACK_BYTES)
            .spawn(move || {
                for (digest, bytes, reply) in queue {
                    let compiled = Component::new(&engine, &bytes).map_err(|error| {
                        // The engine refuses every refused feature itself;
                        // the classifier chooses the refusal's sentence.
                        match classify(&bytes) {
                            Ok(()) => words::not_compiled(&format!("{error:#}")),
                            Err(refusal) => {
                                crate::log_line!(
                                    "cyfr-runner: the reagent {digest} is refused ({refusal:?})"
                                );
                                unadmitted(refusal, &digest)
                            }
                        }
                    });
                    let compiled = compiled.and_then(|component| {
                        let memories = defined_memories(&bytes)
                            .map_err(|error| words::not_compiled(&error.to_string()))?;
                        Ok(Compiled {
                            component,
                            memories,
                        })
                    });
                    let _ = reply.send(compiled);
                }
            })?;
        Ok(Compiler { jobs })
    }

    async fn compile(&self, digest: &str, bytes: Vec<u8>) -> Result<Compiled, String> {
        let (reply, compiled) = tokio::sync::oneshot::channel();
        self.jobs
            .send((digest.to_owned(), bytes, reply))
            .map_err(|_| words::not_compiled("the compile thread has ended"))?;
        compiled
            .await
            .unwrap_or_else(|_| Err(words::not_compiled("the compile thread has ended")))
    }
}
