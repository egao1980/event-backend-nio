# event-backend-nio

On ABCL, loading NIO registers `make-nio-backend` when no default exists.
Loading libuv takes precedence in either load order.
`run-promise` and `await` can then create a loop on demand. Explicit backend
choices and dynamic bindings still take priority.

JVM **NIO `Selector`** backend for [`event-protocol`](https://github.com/egao1980/event-protocol). **ABCL-only.**

## Why

On the JVM, `java.nio` beats libuv-via-JNA (no FFI trampoline). This is the ABCL event-loop path; SBCL/CCL stay on `event-backend-libuv`.

## Usage

```lisp
(asdf:load-system "event-backend-nio")
(let* ((b (event-backend-nio:make-nio-backend))
       (loop (event-protocol:make-event-loop b)))
  (event-protocol:defer b loop (lambda () (print :hi)))
  (event-protocol:run b loop :stop-when-idle t)
  (event-protocol:close-event-loop b loop))
```

`register-io` takes a `java.nio.channels.SelectableChannel` (not an OS fd integer).

`submit` with no `:executor` uses a per-loop [`cl-stack-executors`](https://github.com/egao1980/cl-stack-executors) thread pool. Pass a function of one thunk to override.

A default `run` waits for `submit` tasks and their callbacks (0.1.5, [#14](https://github.com/egao1980/event-backend-nio/issues/14)). A thunk that never returns keeps it going; `stop` ends it. A canceled timer does not keep it going (0.2.0).

`stop` and `close-event-loop` work from any thread and in a callback (0.2.0). `close-event-loop` does not wait for `submit` thunks still running. A serious condition that is no error comes out of `run`. The rules are event-protocol's, [which thread may do what](https://github.com/egao1980/event-protocol#which-thread-may-do-what).

## Tests

```bash
abcl --batch --load …   # or ros use abcl-bin
# asdf:test-system "event-backend-nio"
```

Requires JDK 11+ (Selector / HttpClient era).
