/* WebAssembly only: the exception tag of setjmp/longjmp. Clang's
   -wasm-enable-sjlj lowering throws and catches `__c_longjmp`, and wasi-libc's
   runtime (setjmp/wasm32/rt.c, compiled into Zig's libc) throws it, but
   neither defines it: wasi-sdk does, in its own libsetjmp. */
        .globl __c_longjmp
        .tagtype __c_longjmp i32
__c_longjmp:
