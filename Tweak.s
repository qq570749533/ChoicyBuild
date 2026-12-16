// Include the generated assembly file (arm64e only)

#if !__has_include("gen.arm64e.s")
#error "Generated assembly file not found, please run gen_asm.sh with a recent enough clang to support __attribute__((musttail))"
#endif

#ifdef __arm64e__
#include "gen.arm64e.s"
#else
#error "This build targets arm64e only"
#endif
