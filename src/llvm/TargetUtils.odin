package llvm

InitializeAllTargetInfos :: proc() {
	InitializeAArch64TargetInfo()
	InitializeAMDGPUTargetInfo()
	InitializeARMTargetInfo()
	InitializeAVRTargetInfo()
	InitializeBPFTargetInfo()
	InitializeHexagonTargetInfo()
	InitializeLanaiTargetInfo()
	InitializeLoongArchTargetInfo()
	InitializeMipsTargetInfo()
	InitializeMSP430TargetInfo()
	InitializeNVPTXTargetInfo()
	InitializePowerPCTargetInfo()
	InitializeRISCVTargetInfo()
	InitializeSparcTargetInfo()
	InitializeSPIRVTargetInfo()
	InitializeSystemZTargetInfo()
	InitializeVETargetInfo()
	InitializeWebAssemblyTargetInfo()
	InitializeX86TargetInfo()
	InitializeXCoreTargetInfo()
}

InitializeAllTargets :: proc() {
	InitializeAArch64Target()
	InitializeAMDGPUTarget()
	InitializeARMTarget()
	InitializeAVRTarget()
	InitializeBPFTarget()
	InitializeHexagonTarget()
	InitializeLanaiTarget()
	InitializeLoongArchTarget()
	InitializeMipsTarget()
	InitializeMSP430Target()
	InitializeNVPTXTarget()
	InitializePowerPCTarget()
	InitializeRISCVTarget()
	InitializeSparcTarget()
	InitializeSPIRVTarget()
	InitializeSystemZTarget()
	InitializeVETarget()
	InitializeWebAssemblyTarget()
	InitializeX86Target()
	InitializeXCoreTarget()
}

InitializeAllTargetMCs :: proc() {
	InitializeAArch64TargetMC()
	InitializeAMDGPUTargetMC()
	InitializeARMTargetMC()
	InitializeAVRTargetMC()
	InitializeBPFTargetMC()
	InitializeHexagonTargetMC()
	InitializeLanaiTargetMC()
	InitializeLoongArchTargetMC()
	InitializeMipsTargetMC()
	InitializeMSP430TargetMC()
	InitializeNVPTXTargetMC()
	InitializePowerPCTargetMC()
	InitializeRISCVTargetMC()
	InitializeSparcTargetMC()
	InitializeSPIRVTargetMC()
	InitializeSystemZTargetMC()
	InitializeVETargetMC()
	InitializeWebAssemblyTargetMC()
	InitializeX86TargetMC()
	InitializeXCoreTargetMC()
}

InitializeAllAsmPrinters :: proc() {
	InitializeAArch64AsmPrinter()
	InitializeAMDGPUAsmPrinter()
	InitializeARMAsmPrinter()
	InitializeAVRAsmPrinter()
	InitializeBPFAsmPrinter()
	InitializeHexagonAsmPrinter()
	InitializeLanaiAsmPrinter()
	InitializeLoongArchAsmPrinter()
	InitializeMipsAsmPrinter()
	InitializeMSP430AsmPrinter()
	InitializeNVPTXAsmPrinter()
	InitializePowerPCAsmPrinter()
	InitializeRISCVAsmPrinter()
	InitializeSparcAsmPrinter()
	InitializeSPIRVAsmPrinter()
	InitializeSystemZAsmPrinter()
	InitializeVEAsmPrinter()
	InitializeWebAssemblyAsmPrinter()
	InitializeX86AsmPrinter()
	InitializeXCoreAsmPrinter()
}

InitializeAllAsmParsers :: proc() {
	InitializeAArch64AsmParser()
	InitializeAMDGPUAsmParser()
	InitializeARMAsmParser()
	InitializeAVRAsmParser()
	InitializeBPFAsmParser()
	InitializeHexagonAsmParser()
	InitializeLanaiAsmParser()
	InitializeLoongArchAsmParser()
	InitializeMipsAsmParser()
	InitializeMSP430AsmParser()
	InitializePowerPCAsmParser()
	InitializeRISCVAsmParser()
	InitializeSparcAsmParser()
	InitializeSystemZAsmParser()
	InitializeVEAsmParser()
	InitializeWebAssemblyAsmParser()
	InitializeX86AsmParser()
}

InitializeAllDisassemblers :: proc() {
	InitializeAArch64Disassembler()
	InitializeAMDGPUDisassembler()
	InitializeARMDisassembler()
	InitializeAVRDisassembler()
	InitializeBPFDisassembler()
	InitializeHexagonDisassembler()
	InitializeLanaiDisassembler()
	InitializeLoongArchDisassembler()
	InitializeMipsDisassembler()
	InitializeMSP430Disassembler()
	InitializePowerPCDisassembler()
	InitializeRISCVDisassembler()
	InitializeSparcDisassembler()
	InitializeSystemZDisassembler()
	InitializeVEDisassembler()
	InitializeWebAssemblyDisassembler()
	InitializeX86Disassembler()
	InitializeXCoreDisassembler()
}

InitializeNativeTarget :: proc() -> Bool {
	when false {} else when ODIN_ARCH == .amd64 {
		InitializeX86TargetInfo()
		InitializeX86Target()
		InitializeX86TargetMC()
		return 0
	} else when ODIN_ARCH == .i386 {
		InitializeX86TargetInfo()
		InitializeX86Target()
		InitializeX86TargetMC()
		return 0
	} else when ODIN_ARCH == .arm64 {
		InitializeAArch64TargetInfo()
		InitializeAArch64Target()
		InitializeAArch64TargetMC()
		return 0
	} else when ODIN_ARCH == .arm32 {
		InitializeARMTargetInfo()
		InitializeARMTarget()
		InitializeARMTargetMC()
		return 0
	} else when ODIN_ARCH == .riscv64 {
		InitializeRISCVTargetInfo()
		InitializeRISCVTarget()
		InitializeRISCVTargetMC()
		return 0
	} else when ODIN_ARCH == .wasm32 {
		InitializeWebAssemblyTargetInfo()
		InitializeWebAssemblyTarget()
		InitializeWebAssemblyTargetMC()
		return 0
	} else when ODIN_ARCH == .wasm64p32 {
		InitializeWebAssemblyTargetInfo()
		InitializeWebAssemblyTarget()
		InitializeWebAssemblyTargetMC()
		return 0
	} else {return 1}
}

InitializeNativeAsmParser :: proc() -> Bool {
	when false {} else when ODIN_ARCH == .amd64 {
		InitializeX86AsmParser()
		return 0
	} else when ODIN_ARCH == .i386 {
		InitializeX86AsmParser()
		return 0
	} else when ODIN_ARCH == .arm64 {
		InitializeAArch64AsmParser()
		return 0
	} else when ODIN_ARCH == .arm32 {
		InitializeARMAsmParser()
		return 0
	} else when ODIN_ARCH == .riscv64 {
		InitializeRISCVAsmParser()
		return 0
	} else when ODIN_ARCH == .wasm32 {
		InitializeWebAssemblyAsmParser()
		return 0
	} else when ODIN_ARCH == .wasm64p32 {
		InitializeWebAssemblyAsmParser()
		return 0
	} else {return 1}
}

InitializeNativeAsmPrinter :: proc() -> Bool {
	when false {} else when ODIN_ARCH == .amd64 {
		InitializeX86AsmPrinter()
		return 0
	} else when ODIN_ARCH == .i386 {
		InitializeX86AsmPrinter()
		return 0
	} else when ODIN_ARCH == .arm64 {
		InitializeAArch64AsmPrinter()
		return 0
	} else when ODIN_ARCH == .arm32 {
		InitializeARMAsmPrinter()
		return 0
	} else when ODIN_ARCH == .riscv64 {
		InitializeRISCVAsmPrinter()
		return 0
	} else when ODIN_ARCH == .wasm32 {
		InitializeWebAssemblyAsmPrinter()
		return 0
	} else when ODIN_ARCH == .wasm64p32 {
		InitializeWebAssemblyAsmPrinter()
		return 0
	} else {return 1}
}

InitializeNativeDisassembler :: proc() -> Bool {
	when false {} else when ODIN_ARCH == .amd64 {
		InitializeX86Disassembler()
		return 0
	} else when ODIN_ARCH == .i386 {
		InitializeX86Disassembler()
		return 0
	} else when ODIN_ARCH == .arm64 {
		InitializeAArch64Disassembler()
		return 0
	} else when ODIN_ARCH == .arm32 {
		InitializeARMDisassembler()
		return 0
	} else when ODIN_ARCH == .riscv64 {
		InitializeRISCVDisassembler()
		return 0
	} else when ODIN_ARCH == .wasm32 {
		InitializeWebAssemblyDisassembler()
		return 0
	} else when ODIN_ARCH == .wasm64p32 {
		InitializeWebAssemblyDisassembler()
		return 0
	} else {return 1}
}
