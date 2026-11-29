# Contract
## Channels and groups

1. Finish **all `addGroup` calls before** any thread pushes to or waits on the channel.
2. Delete a **channel** only when no thread is pushing, popping or waiting on it.
3. Delete a **group** only when every channel using it has stopped pushing (or has been deleted) and no thread is waiting on it.
4. Pop and free all messages **before deleting a channel**, otherwise they leak.
5. Delete channels and groups yourself before exit. `deinit` does not free them.
6. Never use a pointer after deleting it, including deleting it again.

## Memory

7. After a successful push, the **receiver** owns the buffer and must free it. If the push fails, the **sender** still owns it and must retry or free it.
8. Free each buffer exactly once, with the **same pointer and length** it was allocated with. Only free buffers from `SGR_Memory_Alloc`, or ones using the same allocator and alignment.

## Wait

9. `wait` returning `true` does not guarantee that `pop` succeeds, because another consumer may take the message first. Always check the result of `pop`.
10. `timeout_ms`: `0` means don't block, `0xFFFFFFFF` means wait forever.

## Threads

11. Only the **main VM** has `createThread`, and only the main thread calls `init`/`deinit`.
12. Child threads must **exit on their own** (e.g. on a `stop` message), otherwise `deinit` hangs.
13. An uncaught Lua error in a child thread **panics the whole app**. Use `pcall` if you want to handle it.
14. Call `registerCallbackFunctions` and `registerErrorHandler` only from the main VM.
15. Don't pass Lua objects between VMs. Send data through channels or the args string.
## Multiplatform luastd 3 function
[Open multiplatform luastd contract](multi_platform_luastd.md)