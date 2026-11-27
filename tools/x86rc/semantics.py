"""semantics.py - C for one x86 instruction (S3)."""
from ir import Emitter, Insn, Unsupported
def emit(insn: Insn, e: Emitter) -> None: raise Unsupported(insn)
def cond(cc: str, e: Emitter) -> str: raise Unsupported(cc)
