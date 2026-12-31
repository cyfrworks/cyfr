// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Linux: lets go of what the framework keeps for a page that is gone.
//!
//! For each window's folder the framework has a context with a file of cookies,
//! which none of our pages is of. Elsewhere it drops one with the last window
//! of its folder, and here never. The engine runs a network process for each,
//! so every card and every page shown would leave one behind until the program
//! ends.

use std::sync::PoisonError;

use tauri::EventLoopMessage;
use tauri_runtime_wry::tao::event::Event;
use tauri_runtime_wry::tao::event_loop::{ControlFlow, EventLoopProxy, EventLoopWindowTarget};
use tauri_runtime_wry::{
    Context, EventLoopIterationContext, Message, Plugin, PluginBuilder, WebContextStore,
};

pub(crate) struct Contexts;

impl PluginBuilder<EventLoopMessage> for Contexts {
    type Plugin = Self;

    fn build(self, _: Context<EventLoopMessage>) -> Self {
        self
    }
}

impl Plugin<EventLoopMessage> for Contexts {
    fn on_event(
        &mut self,
        event: &Event<Message<EventLoopMessage>>,
        _: &EventLoopWindowTarget<Message<EventLoopMessage>>,
        _: &EventLoopProxy<Message<EventLoopMessage>>,
        _: &mut ControlFlow,
        _: EventLoopIterationContext<'_, EventLoopMessage>,
        contexts: &WebContextStore,
    ) -> bool {
        // Once whatever took a window away has been done.
        if matches!(event, Event::MainEventsCleared) {
            let mut contexts = contexts.lock().unwrap_or_else(PoisonError::into_inner);
            contexts.retain(|_, context| !context.referenced_by_webviews.is_empty());
        }
        false
    }
}
