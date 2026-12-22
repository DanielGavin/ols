package odinfmt_test

add_by_name :: asm(a, b: u64) -> (r: u64) [
	fn: proc "c" (),
	result: u64 #no_init,
	a -> r = %rax,
	#pure,
	#volatile,
	#clobber %rcx,
	#clobber memory,
	#preserve %rbp,
] {
	mov r, a
	add r, b
	call fn
	ret
}

memory_operands :: asm(p: [^]u32, i: int, $K: i64) -> (r: u32) [
	#clobber memory,
	t: u64,
	sd: u32 = t,
	#align_stack,
	// matches the stack layout
] {
	mov [p + i*4]:u32, 1
	fld [p + i << 2 - 8]:f32
	ldr r, #pre [p - 8]:u64
	ldr r, #post [p + K]
	mov ax, [%fs: p + i*2 + 4]:u16
	lea t, [.table]
	mov r, [t]:u32
	jmp .done
.table:
	#byte 1, 0, 0, 0
.done:
	nop
}

register_groups :: asm() -> (r: u64) {
	ldp {v0, v1, v2}:u64, [%sp - 16]
	ldp {v0..<v3}:u64, [%sp - 16]
	mov %rax, %flags.z
	ret
}

single_line :: asm() { nop; ret }

asm_comments :: asm() {
	// leading comment
	nop // trailing comment
	#byte 1, 2 // directive comment
}

diverging :: asm() -> ! [#volatile] {
}
