package main

import "core:c"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "llvm"

LLVM_Backend :: struct {
	ir:                ^Ir,
	target:            llvm.TargetRef,
	target_triple:     cstring,
	target_machine:    llvm.TargetMachineRef,
	data_layout:       llvm.TargetDataRef,
	abi:               Abi_Target,
	ctx:               llvm.ContextRef,
	builder:           llvm.BuilderRef,
	module:            llvm.ModuleRef,
	function:          llvm.ValueRef,
	globals:           [dynamic]llvm.ValueRef,
	functions:         [dynamic]llvm.ValueRef,
	foreign_functions: [dynamic]llvm.ValueRef,
	foreign_abis:      [dynamic]Abi_Function,
	blocks:            [dynamic]llvm.BasicBlockRef,
	cached_types:      map[Ir_Index]llvm.TypeRef,
	cached_values:     map[Ir_Index]llvm.ValueRef,
}

llvm_init :: proc(l: ^LLVM_Backend, name: cstring, ir: ^Ir) {
	l.ir = ir

	llvm.InitializeNativeTarget()
	llvm.InitializeNativeAsmParser()
	llvm.InitializeNativeAsmPrinter()

	l.target_triple = llvm.GetDefaultTargetTriple()

	llvm.GetTargetFromTriple(l.target_triple, &l.target, nil)

	l.target_machine = llvm.CreateTargetMachine(
		l.target,
		l.target_triple,
		"generic",
		"",
		.Default,
		.PIC,
		.Default,
	)

	l.data_layout = llvm.CreateTargetDataLayout(l.target_machine)
	l.abi = abi_target(l.target_triple)

	l.ctx = llvm.ContextCreate()
	l.builder = llvm.CreateBuilderInContext(l.ctx)
	l.module = llvm.ModuleCreateWithNameInContext(name, l.ctx)

	// Set these before compiling any types or generating IR.
	llvm.SetModuleDataLayout(l.module, l.data_layout)
	llvm.SetTarget(l.module, l.target_triple)

	l.cached_types = make(map[Ir_Index]llvm.TypeRef, len(l.ir.types))
	l.cached_values = make(map[Ir_Index]llvm.ValueRef, len(l.ir.values))
}

llvm_commit :: proc(l: ^LLVM_Backend, output_file_path: string, link_libraries: []string) {
	pbo := llvm.CreatePassBuilderOptions()

	llvm.PassBuilderOptionsSetVerifyEach(pbo, 1)
	llvm.PassBuilderOptionsSetLoopUnrolling(pbo, 1)
	llvm.PassBuilderOptionsSetLoopVectorization(pbo, 1)
	llvm.PassBuilderOptionsSetSLPVectorization(pbo, 1)

	llvm.RunPasses(l.module, "default<O2>", l.target_machine, pbo)

	llvm.SetModuleDataLayout(l.module, llvm.CreateTargetDataLayout(l.target_machine))
	llvm.SetTarget(l.module, l.target_triple)

	output_file_path := filepath.base(output_file_path)

	when ODIN_OS == .Windows {
		output_file_path = fmt.tprintf("%s.exe", output_file_path)
	}

	object_file_path := fmt.tprintf("%s.o", output_file_path)

	llvm.TargetMachineEmitToFile(
		l.target_machine,
		l.module,
		strings.clone_to_cstring(object_file_path),
		.ObjectFile,
		nil,
	)

	command := make([dynamic]string)

	append(
		&command,
		"clang",
		object_file_path,
		"-o",
		output_file_path,
		"-lm" when ODIN_OS != .Windows else "",
	)

	for link_library in link_libraries {
		append(&command, fmt.tprintf("-l%s", link_library))
	}

	state, _, stderr, _ := os.process_exec({command = command[:]}, context.allocator)

	if state.exit_code != 0 {
		fmt.println("clang faild to link the program:")
		fmt.println(string(stderr))
	}

	os.remove(object_file_path)
}

llvm_start :: proc(l: ^LLVM_Backend) {
	for binding in l.ir.globals {
		llvm_type := llvm_compile_type(l, l.ir.values[binding.value].type)

		append(
			&l.globals,
			llvm.AddGlobal(l.module, llvm_type, strings.clone_to_cstring(binding.name.value)),
		)
	}

	for function in l.ir.foreign_functions {
		abi := abi_lower_function(l, function.type)

		llvm_function := llvm.AddFunction(
			l.module,
			strings.clone_to_cstring(function.name.value),
			abi.type,
		)

		llvm.SetLinkage(llvm_function, .ExternalLinkage)

		// Attributes must be attached to the declaration as well as call sites.
		for attr in abi.attrs {
			llvm.AddAttributeAtIndex(llvm_function, attr.index, attr.attr)
		}

		append(&l.foreign_functions, llvm_function)
		append(&l.foreign_abis, abi)
	}

	for function in l.ir.functions {
		llvm_type := llvm_compile_type(l, function.type)

		append(
			&l.functions,
			llvm.AddFunction(l.module, strings.clone_to_cstring(function.name.value), llvm_type),
		)
	}

	for binding, i in l.ir.globals {
		llvm_value := llvm_compile_value(l, binding.value)

		llvm.SetInitializer(l.globals[i], llvm_value)
	}

	for function, i in l.ir.functions {
		l.function = l.functions[i]

		clear(&l.blocks)

		clear(&l.cached_values)

		reserve(&l.blocks, len(function.blocks))

		for block, i in function.blocks {
			append(&l.blocks, llvm.AppendBasicBlock(l.function, fmt.ctprintf("b%v", i)))
		}

		for block, i in function.blocks {
			llvm.PositionBuilderAtEnd(l.builder, l.blocks[i])

			for instruction in block.instructions {
				llvm_compile_instruction(l, instruction)
			}
		}
	}
}

make_slice :: proc(l: ^LLVM_Backend, ptr_val, len_val: llvm.ValueRef) -> llvm.ValueRef {
	if llvm.IsConstant(ptr_val) != 0 && llvm.IsConstant(len_val) != 0 {
		vals := [2]llvm.ValueRef{ptr_val, len_val}
		return llvm.ConstStructInContext(l.ctx, &vals[0], len(vals), Packed = 0)
	}

	fields := [2]llvm.TypeRef{llvm.PointerTypeInContext(l.ctx, 0), llvm.Int64TypeInContext(l.ctx)}
	slice_type := llvm.StructTypeInContext(l.ctx, &fields[0], len(fields), Packed = 0)

	agg := llvm.GetPoison(slice_type)
	agg = llvm.BuildInsertValue(l.builder, agg, ptr_val, 0, "")
	agg = llvm.BuildInsertValue(l.builder, agg, len_val, 1, "")
	return agg
}

llvm_compile_type :: proc(l: ^LLVM_Backend, type_id: Ir_Index) -> (llvm_type: llvm.TypeRef) {
	if cached_type, ok := l.cached_types[type_id]; ok {
		return cached_type
	}

	type := l.ir.types[type_id]

	switch type.tag {
	case .Void:
		llvm_type = llvm.VoidTypeInContext(l.ctx)

	case .Single_Pointer, .Multi_Pointer:
		llvm_type = llvm.PointerTypeInContext(l.ctx, 0)

	case .Signed_Int, .Unsigned_Int:
		llvm_type = llvm.IntTypeInContext(l.ctx, u32(type.a))

	case .Bool:
		llvm_type = llvm.IntTypeInContext(l.ctx, 1)

	case .Float:
		switch type.a {
		case 16:
			llvm_type = llvm.HalfTypeInContext(l.ctx)
		case 32:
			llvm_type = llvm.FloatTypeInContext(l.ctx)
		case 64:
			llvm_type = llvm.DoubleTypeInContext(l.ctx)
		case:
			assert(false, "should be unreachable")
		}

	case .Array:
		child_type := llvm_compile_type(l, type.a)
		llvm_type = llvm.ArrayType2(child_type, u64(type.b))

	case .Function:
		params_info := type.a

		param_count := int(l.ir.extra[params_info])

		param_types := make([]llvm.TypeRef, param_count)

		for i in 0 ..< param_count {
			param_type_id := l.ir.extra[params_info + 1 + Ir_Index(i)]
			param_types[i] = llvm_compile_type(l, param_type_id)
		}

		return_type := llvm_compile_type(l, type.b)

		llvm_type = llvm.FunctionType(return_type, raw_data(param_types), u32(param_count), 0)

	case .Untyped_Int:
		llvm_type = llvm.Int64TypeInContext(l.ctx)

	case .Untyped_Float:
		llvm_type = llvm.DoubleTypeInContext(l.ctx)

	case .Slice:
		element_types := []llvm.TypeRef {
			llvm.PointerTypeInContext(l.ctx, 0),
			llvm.Int64TypeInContext(l.ctx),
		}

		llvm_type = llvm.StructTypeInContext(
			l.ctx,
			raw_data(element_types),
			u32(len(element_types)),
			Packed = 0,
		)

	case .Struct:
		fields_base := l.ir.extra[type.b]
		fields_count := l.ir.extra[type.b + 1]

		element_types := make([]llvm.TypeRef, fields_count)

		for i in 0 ..< fields_count {
			field_type_id := l.ir.extra[fields_base + 1 + i * 2]
			element_types[i] = llvm_compile_type(l, field_type_id)
		}

		if type.a == IR_INVALID {
			llvm_type = llvm.StructTypeInContext(
				l.ctx,
				raw_data(element_types),
				u32(len(element_types)),
				Packed = 0,
			)
		} else {
			llvm_type = llvm.StructCreateNamed(l.ctx, strings.clone_to_cstring(l.ir.names[type.a]))

			llvm.StructSetBody(
				llvm_type,
				raw_data(element_types),
				u32(len(element_types)),
				Packed = 0,
			)
		}

	case .Enum:
		return llvm_compile_type(l, l.ir.extra[type.b])

	case .Type:
		assert(false, "should be unreachable")
	}

	l.cached_types[type_id] = llvm_type

	return
}

llvm_compile_value :: proc(l: ^LLVM_Backend, value_id: Ir_Index) -> (llvm_value: llvm.ValueRef) {
	if cached_value, ok := l.cached_values[value_id]; ok {
		return cached_value
	}

	value := l.ir.values[value_id]

	value_type := l.ir.types[value.type]

	llvm_value_type := llvm_compile_type(l, value.type)

	#partial switch value.tag {
	case .Int:
		llvm_value = llvm.ConstInt(llvm_value_type, extract_int_value(value), 0)

	case .Float:
		llvm_value = llvm.ConstReal(llvm_value_type, extract_float_value(value))

	case .Bool:
		llvm_value = llvm.ConstInt(llvm_value_type, u64(value.a), 0)

	case .Zero, .Null:
		llvm_value = llvm.ConstNull(llvm_value_type)

	case .Add:
		a := llvm_compile_value(l, value.a)
		b := llvm_compile_value(l, value.b)

		if is_float_type(value_type) {
			llvm_value = llvm.BuildFAdd(l.builder, a, b, "")
		} else {
			llvm_value = llvm.BuildAdd(l.builder, a, b, "")
		}

	case .Sub:
		a := llvm_compile_value(l, value.a)
		b := llvm_compile_value(l, value.b)

		if is_float_type(value_type) {
			llvm_value = llvm.BuildFSub(l.builder, a, b, "")
		} else {
			llvm_value = llvm.BuildSub(l.builder, a, b, "")
		}

	case .Mul:
		a := llvm_compile_value(l, value.a)
		b := llvm_compile_value(l, value.b)

		if is_float_type(value_type) {
			llvm_value = llvm.BuildFMul(l.builder, a, b, "")
		} else {
			llvm_value = llvm.BuildMul(l.builder, a, b, "")
		}

	case .Div:
		a := llvm_compile_value(l, value.a)
		b := llvm_compile_value(l, value.b)

		signed := value_type.tag == .Signed_Int

		if is_float_type(value_type) {
			llvm_value = llvm.BuildFDiv(l.builder, a, b, "")
		} else if signed {
			llvm_value = llvm.BuildSDiv(l.builder, a, b, "")
		} else {
			llvm_value = llvm.BuildUDiv(l.builder, a, b, "")
		}

	case .Mod:
		a := llvm_compile_value(l, value.a)
		b := llvm_compile_value(l, value.b)

		signed := value_type.tag == .Signed_Int

		if is_float_type(value_type) {
			llvm_value = llvm.BuildFRem(l.builder, a, b, "")
		} else if signed {
			llvm_value = llvm.BuildSRem(l.builder, a, b, "")
		} else {
			llvm_value = llvm.BuildURem(l.builder, a, b, "")
		}

	case .Bit_Or:
		a := llvm_compile_value(l, value.a)
		b := llvm_compile_value(l, value.b)

		llvm_value = llvm.BuildOr(l.builder, a, b, "")

	case .Bit_Xor:
		a := llvm_compile_value(l, value.a)
		b := llvm_compile_value(l, value.b)

		llvm_value = llvm.BuildXor(l.builder, a, b, "")

	case .Bit_And:
		a := llvm_compile_value(l, value.a)
		b := llvm_compile_value(l, value.b)

		llvm_value = llvm.BuildAnd(l.builder, a, b, "")

	case .Bit_Shl:
		a := llvm_compile_value(l, value.a)
		b := llvm_compile_value(l, value.b)

		llvm_value = llvm.BuildShl(l.builder, a, b, "")

	case .Bit_Shr:
		a := llvm_compile_value(l, value.a)
		b := llvm_compile_value(l, value.b)

		signed := value_type.tag == .Signed_Int

		if signed {
			llvm_value = llvm.BuildAShr(l.builder, a, b, "")
		} else {
			llvm_value = llvm.BuildLShr(l.builder, a, b, "")
		}

	case .Eql, .Neq, .Lt, .Gt, .Lte, .Gte:
		a := llvm_compile_value(l, value.a)
		b := llvm_compile_value(l, value.b)

		operand_type := l.ir.types[l.ir.values[value.a].type]

		signed := operand_type.tag == .Signed_Int

		if is_float_type(operand_type) {
			#partial switch value.tag {
			case .Eql:
				llvm_value = llvm.BuildFCmp(l.builder, .OEQ, a, b, "")
			case .Neq:
				llvm_value = llvm.BuildFCmp(l.builder, .ONE, a, b, "")
			case .Lt:
				llvm_value = llvm.BuildFCmp(l.builder, .OLT, a, b, "")
			case .Gt:
				llvm_value = llvm.BuildFCmp(l.builder, .OGT, a, b, "")
			case .Lte:
				llvm_value = llvm.BuildFCmp(l.builder, .OLE, a, b, "")
			case .Gte:
				llvm_value = llvm.BuildFCmp(l.builder, .OGE, a, b, "")
			}
		} else {
			#partial switch value.tag {
			case .Eql:
				llvm_value = llvm.BuildICmp(l.builder, .EQ, a, b, "")
			case .Neq:
				llvm_value = llvm.BuildICmp(l.builder, .NE, a, b, "")
			case .Lt:
				llvm_value = llvm.BuildICmp(l.builder, signed ? .SLT : .ULT, a, b, "")
			case .Gt:
				llvm_value = llvm.BuildICmp(l.builder, signed ? .SGT : .UGT, a, b, "")
			case .Lte:
				llvm_value = llvm.BuildICmp(l.builder, signed ? .SLE : .ULE, a, b, "")
			case .Gte:
				llvm_value = llvm.BuildICmp(l.builder, signed ? .SGE : .UGE, a, b, "")
			}
		}

	case .Negate:
		a := llvm_compile_value(l, value.a)

		if is_float_type(value_type) {
			llvm_value = llvm.BuildFNeg(l.builder, a, "")
		} else {
			llvm_value = llvm.BuildNeg(l.builder, a, "")
		}

	case .Bool_Not, .Bit_Not:
		a := llvm_compile_value(l, value.a)

		llvm_value = llvm.BuildNot(l.builder, a, "")

	case .Alloca:
		llvm_element_type := llvm_compile_type(l, value.a)

		alloca_block := llvm.GetEntryBasicBlock(l.function)

		ip := llvm.GetInsertBlock(l.builder)

		first := llvm.GetFirstInstruction(alloca_block)

		if first != nil {
			llvm.PositionBuilderBefore(l.builder, first)
		} else {
			llvm.PositionBuilderAtEnd(l.builder, alloca_block)
		}

		llvm_value = llvm.BuildAlloca(l.builder, llvm_element_type, "")

		llvm.PositionBuilderAtEnd(l.builder, ip)

	case .Load:
		pointer_value := l.ir.values[value.a]

		llvm_pointer_value := llvm_compile_value(l, value.a)

		if pointer_value.tag == .Get_Element_Ptr {
			llvm_slice := llvm_compile_value(l, pointer_value.a)

			if llvm.IsAConstant(llvm_slice) != nil {
				llvm_slice := llvm_compile_value(l, pointer_value.a)

				index_value := l.ir.values[pointer_value.b]

				if index_value.tag == .Int {
					llvm_value = llvm.BuildExtractValue(
						l.builder,
						llvm_slice,
						u32(extract_int_value(index_value)),
						"",
					)
				} else {
					llvm_value = llvm.BuildLoad2(
						l.builder,
						llvm_value_type,
						llvm_pointer_value,
						"",
					)
				}
			} else {
				llvm_value = llvm.BuildLoad2(l.builder, llvm_value_type, llvm_pointer_value, "")
			}
		} else {
			llvm_value = llvm.BuildLoad2(l.builder, llvm_value_type, llvm_pointer_value, "")
		}

	case .Cast:
		source_id := value.a
		source_type := l.ir.types[l.ir.values[source_id].type]
		source := llvm_compile_value(l, source_id)
		destination := llvm_value_type

		switch source_type.tag {
		case .Bool:
			switch value_type.tag {
			case .Unsigned_Int, .Signed_Int:
				llvm_value = llvm.BuildZExt(l.builder, source, destination, "")
			case .Float:
				as_i64 := llvm.BuildZExt(l.builder, source, llvm.Int64TypeInContext(l.ctx), "")
				llvm_value = llvm.BuildUIToFP(l.builder, as_i64, destination, "")
			case .Bool,
			     .Struct,
			     .Function,
			     .Single_Pointer,
			     .Multi_Pointer,
			     .Slice,
			     .Array,
			     .Untyped_Int,
			     .Untyped_Float,
			     .Enum,
			     .Type,
			     .Void:
				unreachable()
			}

		case .Unsigned_Int:
			switch value_type.tag {
			case .Unsigned_Int:
				llvm_value = llvm.BuildIntCast2(l.builder, source, destination, 0, "")
			case .Signed_Int:
				llvm_value = llvm.BuildIntCast2(l.builder, source, destination, 0, "")
			case .Enum:
				llvm_value = llvm.BuildIntCast2(l.builder, source, destination, 0, "")
			case .Float:
				llvm_value = llvm.BuildUIToFP(l.builder, source, destination, "")
			case .Single_Pointer, .Multi_Pointer:
				llvm_value = llvm.BuildIntToPtr(l.builder, source, destination, "")
			case .Bool,
			     .Struct,
			     .Function,
			     .Slice,
			     .Array,
			     .Untyped_Int,
			     .Untyped_Float,
			     .Type,
			     .Void:
				unreachable()
			}

		case .Signed_Int:
			switch value_type.tag {
			case .Unsigned_Int:
				llvm_value = llvm.BuildIntCast2(l.builder, source, destination, 1, "")
			case .Signed_Int:
				llvm_value = llvm.BuildIntCast2(l.builder, source, destination, 1, "")
			case .Enum:
				llvm_value = llvm.BuildIntCast2(l.builder, source, destination, 1, "")
			case .Float:
				llvm_value = llvm.BuildSIToFP(l.builder, source, destination, "")

			case .Bool,
			     .Struct,
			     .Function,
			     .Single_Pointer,
			     .Multi_Pointer,
			     .Slice,
			     .Array,
			     .Untyped_Int,
			     .Untyped_Float,
			     .Type,
			     .Void:
				unreachable()
			}

		case .Float:
			switch value_type.tag {
			case .Unsigned_Int:
				llvm_value = llvm.BuildFPToUI(l.builder, source, destination, "")
			case .Signed_Int:
				llvm_value = llvm.BuildFPToSI(l.builder, source, destination, "")
			case .Float:
				llvm_value = llvm.BuildFPCast(l.builder, source, destination, "")
			case .Bool,
			     .Enum,
			     .Struct,
			     .Function,
			     .Single_Pointer,
			     .Multi_Pointer,
			     .Slice,
			     .Array,
			     .Untyped_Int,
			     .Untyped_Float,
			     .Type,
			     .Void:
				unreachable()
			}

		case .Single_Pointer, .Multi_Pointer:
			switch value_type.tag {
			case .Unsigned_Int:
				llvm_value = llvm.BuildPtrToInt(l.builder, source, destination, "")
			case .Single_Pointer, .Multi_Pointer:
				llvm_value = llvm.BuildPointerCast(l.builder, source, destination, "")
			case .Bool,
			     .Enum,
			     .Struct,
			     .Signed_Int,
			     .Float,
			     .Function,
			     .Slice,
			     .Array,
			     .Untyped_Int,
			     .Untyped_Float,
			     .Type,
			     .Void:
				unreachable()
			}

		case .Enum:
			llvm_value = llvm.BuildIntCast2(
				l.builder,
				source,
				destination,
				(source_type.tag == .Signed_Int || (value_type.tag == .Enum && l.ir.types[l.ir.extra[value.a]].tag == .Signed_Int)) ? 1 : 0,
				"",
			)

		case .Untyped_Int:
			if is_int_type(value_type) || value_type.tag == .Enum {
				llvm_value = llvm.BuildIntCast2(l.builder, source, destination, 1, "")
			} else if is_float_type(value_type) {
				llvm_value = llvm.BuildSIToFP(l.builder, source, destination, "")
			} else {
				unreachable()
			}

		case .Struct, .Function, .Slice, .Array, .Untyped_Float, .Type, .Void:
			unreachable()
		}

	case .Global:
		llvm_value = l.globals[value.a]

	case .Function:
		llvm_value = l.functions[value.a]

	case .Foreign_Function:
		llvm_value = l.foreign_functions[value.a]

	case .Parameter:
		llvm_value = llvm.GetParam(l.function, u32(value.a))

	case .Get_Slice_Ptr, .Get_Slice_Len:
		slice_type := l.ir.types[l.ir.values[value.a].type]

		llvm_slice := llvm_compile_value(l, value.a)

		if slice_type.tag == .Single_Pointer {
			llvm_slice_ptr_index := llvm.ConstInt(
				llvm.Int8TypeInContext(l.ctx),
				value.tag == .Get_Slice_Ptr ? 0 : 1,
				0,
			)

			llvm_slice_ptr_ptr := llvm.BuildGEP2(
				l.builder,
				llvm_value_type,
				llvm_slice,
				&llvm_slice_ptr_index,
				1,
				"",
			)

			llvm_value = llvm.BuildLoad2(l.builder, llvm_value_type, llvm_slice_ptr_ptr, "")
		} else if slice_type.tag == .Slice {
			llvm_value = llvm.BuildExtractValue(
				l.builder,
				llvm_slice,
				value.tag == .Get_Slice_Ptr ? 0 : 1,
				"",
			)
		}

	case .Get_Element_Ptr:
		assert(
			value_type.tag == .Single_Pointer ||
			value_type.tag == .Multi_Pointer ||
			value_type.tag == .Array,
		)

		llvm_index := llvm_compile_value(l, value.b)

		llvm_value = llvm.BuildGEP2(
			l.builder,
			llvm_compile_type(l, value_type.a),
			llvm_compile_value(l, value.a),
			&llvm_index,
			1,
			"",
		)

	case .Get_Array_Element:
		llvm_value = llvm.BuildExtractElement(
			l.builder,
			llvm_compile_value(l, value.a),
			llvm_compile_value(l, value.b),
			"",
		)
	case .Get_Struct_Field:
		llvm_value = llvm.BuildExtractValue(
			l.builder,
			llvm_compile_value(l, value.a),
			u32(value.b),
			"",
		)


	case .Call:
		callee_value := l.ir.values[value.a]

		callee_type_id := callee_value.type

		if l.ir.types[callee_type_id].tag == .Single_Pointer {
			callee_type_id = l.ir.types[callee_type_id].a
		}

		assert(l.ir.types[callee_type_id].tag == .Function)

		llvm_callee_type := llvm_compile_type(l, callee_type_id)
		llvm_callee := llvm_compile_value(l, value.a)

		args_data := l.ir.extra[value.b:]
		arg_count := int(args_data[0])

		args := make([]llvm.ValueRef, arg_count)
		defer delete(args)

		for i in 0 ..< arg_count {
			arg_id := args_data[i + 1]
			args[i] = llvm_compile_value(l, arg_id)
		}

		if callee_value.tag == .Foreign_Function {
			// Foreign functions use the platform C ABI.
			abi := l.foreign_abis[callee_value.a]

			llvm_value = abi_call(l, abi, llvm_callee, args)
		} else {
			// Internal functions retain the language's native ABI.
			llvm_value = llvm.BuildCall2(
				l.builder,
				llvm_callee_type,
				llvm_callee,
				raw_data(args),
				u32(arg_count),
				"",
			)
		}

	case .String:
		string_value := llvm.ConstStringInContext2(
			l.ctx,
			cstring(&l.ir.strings[value.a]),
			c.size_t(value.b),
			DontNullTerminate = 0,
		)

		string_global := llvm.AddGlobal(l.module, llvm.TypeOf(string_value), "")

		llvm.SetInitializer(string_global, string_value)

		constant_vals := []llvm.ValueRef {
			string_global,
			llvm.ConstInt(llvm.Int64TypeInContext(l.ctx), u64(value.b), 0),
		}

		llvm_value = llvm.ConstStructInContext(
			l.ctx,
			raw_data(constant_vals),
			u32(len(constant_vals)),
			Packed = 0,
		)

	case .Struct:
		fields_base := value.a
		fields_count := value.b

		fields := make([dynamic]llvm.ValueRef)

		defer delete(fields)

		all_consts := true

		for i in 0 ..< fields_count {
			field := llvm_compile_value(l, l.ir.extra[fields_base + i])

			append(&fields, field)

			if llvm.IsConstant(field) == 0 {
				all_consts = false
			}
		}


		if all_consts {
			llvm_value = llvm.ConstNamedStruct(llvm_value_type, raw_data(fields), u32(len(fields)))
		} else {
			agg := llvm.GetPoison(llvm_value_type)

			for field, i in fields {
				agg = llvm.BuildInsertValue(l.builder, agg, field, u32(i), "")
			}

			return agg
		}

	case .Slice:
		target := llvm_compile_value(l, value.a)

		target_type_id := l.ir.values[value.a].type
		target_type := l.ir.types[target_type_id]

		start := llvm_compile_value(l, l.ir.extra[value.b])
		end := llvm_compile_value(l, l.ir.extra[value.b + 1])

		is_const :=
			llvm.IsConstant(target) != 0 &&
			llvm.IsConstant(start) != 0 &&
			llvm.IsConstant(end) != 0

		computed_len: llvm.ValueRef

		if is_const {
			computed_len = llvm.ConstSub(end, start)
		} else {
			computed_len = llvm.BuildSub(l.builder, end, start, "")
		}

		#partial switch target_type.tag {
		case .Multi_Pointer:
			child_type := llvm_compile_type(l, target_type.a)
			computed_ptr: llvm.ValueRef

			if is_const {
				computed_ptr = llvm.ConstGEP2(child_type, target, &start, 1)
			} else {
				computed_ptr = llvm.BuildGEP2(l.builder, child_type, target, &start, 1, "")
			}

			llvm_value = make_slice(l, computed_ptr, computed_len)

		case .Slice:
			child_type := llvm_compile_type(l, target_type.a)

			slice_ptr: llvm.ValueRef
			computed_ptr: llvm.ValueRef

			if is_const {
				slice_ptr = llvm.GetAggregateElement(target, 0)
				computed_ptr = llvm.ConstGEP2(child_type, slice_ptr, &start, 1)
			} else {
				slice_ptr = llvm.BuildExtractValue(l.builder, target, 0, "")
				computed_ptr = llvm.BuildGEP2(l.builder, child_type, slice_ptr, &start, 1, "")
			}

			llvm_value = make_slice(l, computed_ptr, computed_len)

		case .Array:
			array_type := llvm_compile_type(l, target_type_id)

			indices := [2]llvm.ValueRef{llvm.ConstInt(llvm.Int32TypeInContext(l.ctx), 0, 0), start}

			computed_ptr: llvm.ValueRef

			if is_const {
				global_array := llvm.AddGlobal(l.module, array_type, "")
				llvm.SetInitializer(global_array, target)
				llvm.SetGlobalConstant(global_array, 1)
				llvm.SetLinkage(global_array, .PrivateLinkage)

				computed_ptr = llvm.ConstInBoundsGEP2(
					array_type,
					global_array,
					&indices[0],
					len(indices),
				)
			} else {
				alloca_block := llvm.GetEntryBasicBlock(l.function)
				ip := llvm.GetInsertBlock(l.builder)
				first := llvm.GetFirstInstruction(alloca_block)

				if first != nil {
					llvm.PositionBuilderBefore(l.builder, first)
				} else {
					llvm.PositionBuilderAtEnd(l.builder, alloca_block)
				}

				array_ptr := llvm.BuildAlloca(l.builder, array_type, "")

				llvm.PositionBuilderAtEnd(l.builder, ip)

				llvm.BuildStore(l.builder, target, array_ptr)

				computed_ptr = llvm.BuildInBoundsGEP2(
					l.builder,
					array_type,
					array_ptr,
					&indices[0],
					len(indices),
					"",
				)
			}

			llvm_value = make_slice(l, computed_ptr, computed_len)

		case:
			unreachable()
		}

	case .Type:
		assert(false, "should be unreachable")
	}

	l.cached_values[value_id] = llvm_value

	return
}

llvm_compile_instruction :: proc(l: ^LLVM_Backend, instruction: Ir_Instruction) {
	switch instruction.tag {
	case .Value:
		llvm_compile_value(l, instruction.a)

	case .Store:
		pointer_value := llvm_compile_value(l, instruction.a)
		value_to_store := llvm_compile_value(l, instruction.b)

		llvm.BuildStore(l.builder, value_to_store, pointer_value)

	case .Branch:
		llvm.BuildBr(l.builder, l.blocks[instruction.a])

	case .Switch:
		condition := llvm_compile_value(l, instruction.a)

		default_block := l.blocks[instruction.b]

		cases_base := l.ir.extra[instruction.c]
		cases_count := l.ir.extra[instruction.c + 1]

		llvm_switch := llvm.BuildSwitch(l.builder, condition, default_block, u32(cases_count))

		for i : Ir_Index = 0; i < cases_count; i += 1 {
			case_value := llvm_compile_value(l, l.ir.extra[cases_base + i * 2])
			case_block := l.blocks[l.ir.extra[cases_base + i * 2 + 1]]

			llvm.AddCase(llvm_switch, case_value, case_block)
		}


	case .Conditional_Branch:
		condition := llvm_compile_value(l, instruction.a)

		then_block := l.blocks[instruction.b]
		else_block := l.blocks[instruction.c]

		llvm.BuildCondBr(l.builder, condition, then_block, else_block)

	case .Return:
		if instruction.a == IR_INVALID {
			llvm.BuildRetVoid(l.builder)
		} else {
			llvm.BuildRet(l.builder, llvm_compile_value(l, instruction.a))
		}

	case .Unreachable:
		llvm.BuildUnreachable(l.builder)
	}
}

// C ABI lowering for foreign functions (x86-64: Win64 and System V).
//
// LLVM doesn't implement the C ABI for first-class structs: a struct argument is split
// into one argument per field, while C wants it packed into an integer, in SSE registers
// or in memory depending on its size and fields. The rules below match what clang emits.

Abi_Target :: enum {
	None, // unknown target, nothing is lowered
	Win64,
	Sys_V,
}

Abi_Kind :: enum {
	Direct, // as is
	Coerce, // struct reinterpreted as one or two register sized scalars
	Indirect, // struct in memory: pointer to a copy (Win64), byval (System V), sret (return)
}

Abi_Class :: enum {
	None,
	SSE,
	Integer,
}

Abi_Arg :: struct {
	kind:      Abi_Kind,
	type:      llvm.TypeRef, // as the IR sees it
	scalars:   [2]llvm.TypeRef, // .Coerce: one per eightbyte
	pieces:    int, // .Coerce: how many scalars are used
	packed:    llvm.TypeRef, // .Coerce: the scalars as a single value
	extension: cstring, // .Direct: "zeroext" / "signext"
}

Abi_Attr :: struct {
	index: u32, // 0 = return value, 1.. = parameters
	attr:  llvm.AttributeRef,
}

Abi_Function :: struct {
	type:   llvm.TypeRef, // lowered function type
	ret:    Abi_Arg,
	params: []Abi_Arg,
	attrs:  [dynamic]Abi_Attr, // applied to the declaration and to every call
}

// Argument registers still free (System V)
Abi_Regs :: struct {
	ints: int,
	sses: int,
}

abi_target :: proc(triple: cstring) -> Abi_Target {
	name := string(triple)

	if !strings.has_prefix(name, "x86_64") {
		return .None
	}

	if strings.contains(name, "windows") || strings.contains(name, "mingw") {
		return .Win64
	}

	return .Sys_V
}

abi_enum_attr :: proc(l: ^LLVM_Backend, name: cstring) -> llvm.AttributeRef {
	kind := llvm.GetEnumAttributeKindForName(name, c.size_t(len(name)))

	return llvm.CreateEnumAttribute(l.ctx, kind, 0)
}

abi_type_attr :: proc(
	l: ^LLVM_Backend,
	name: cstring,
	attr_type: llvm.TypeRef,
) -> llvm.AttributeRef {
	kind := llvm.GetEnumAttributeKindForName(name, c.size_t(len(name)))

	return llvm.CreateTypeAttribute(l.ctx, kind, attr_type)
}

abi_merge :: proc(classes: ^[2]Abi_Class, offset: u64, class: Abi_Class) {
	index := offset / 8

	// INTEGER wins over SSE
	if index < 2 && class > classes[index] {
		classes[index] = class
	}
}

// Classifies the eightbytes of a struct by walking its scalar leaves (System V)
abi_classify :: proc(l: ^LLVM_Backend, type_id: Ir_Index, offset: u64, classes: ^[2]Abi_Class) {
	type := l.ir.types[type_id]

	#partial switch type.tag {
	case .Struct:
		llvm_type := llvm_compile_type(l, type_id)

		fields_base := l.ir.extra[type.b]
		fields_count := l.ir.extra[type.b + 1]

		for i in 0 ..< fields_count {
			field_offset := u64(llvm.OffsetOfElement(l.data_layout, llvm_type, u32(i)))

			abi_classify(l, l.ir.extra[fields_base + 1 + i * 2], offset + field_offset, classes)
		}

	case .Array:
		element_size := u64(llvm.ABISizeOfType(l.data_layout, llvm_compile_type(l, type.a)))

		for i in 0 ..< u64(type.b) {
			abi_classify(l, type.a, offset + i * element_size, classes)
		}

	case .Slice:
		abi_merge(classes, offset, .Integer)
		abi_merge(classes, offset + 8, .Integer)

	case .Float:
		abi_merge(classes, offset, .SSE)

	case:
		abi_merge(classes, offset, .Integer)
	}
}

abi_lower_struct :: proc(l: ^LLVM_Backend, type_id: Ir_Index, regs: ^Abi_Regs, arg: ^Abi_Arg) {
	size := u64(llvm.ABISizeOfType(l.data_layout, arg.type))

	if size == 0 {
		return
	}

	if l.abi == .Win64 {
		// 1, 2, 4 and 8 byte structs travel as an integer of that size, anything else by pointer
		switch size {
		case 1, 2, 4, 8:
			arg.kind = .Coerce
			arg.pieces = 1
			arg.scalars[0] = llvm.IntTypeInContext(l.ctx, u32(size * 8))
			arg.packed = arg.scalars[0]
		case:
			arg.kind = .Indirect
		}

		return
	}

	// System V: a struct goes either entirely in registers or entirely in memory
	pieces := int((size + 7) / 8)

	classes: [2]Abi_Class

	in_registers := pieces <= 2

	if in_registers {
		abi_classify(l, type_id, 0, &classes)

		ints, sses := 0, 0

		for class in classes[:pieces] {
			if class == .SSE {
				sses += 1
			} else {
				ints += 1
			}
		}

		in_registers = ints <= regs.ints && sses <= regs.sses

		if in_registers {
			regs.ints -= ints
			regs.sses -= sses
		}
	}

	if !in_registers {
		arg.kind = .Indirect
		return
	}

	for class, i in classes[:pieces] {
		bytes := min(size - u64(i) * 8, 8)

		switch {
		case class == .SSE && bytes > 4:
			arg.scalars[i] = llvm.DoubleTypeInContext(l.ctx)

		case class == .SSE:
			arg.scalars[i] = llvm.FloatTypeInContext(l.ctx)

		case:
			bits: u32 = 8

			if bytes > 4 {
				bits = 64
			} else if bytes > 2 {
				bits = 32
			} else if bytes > 1 {
				bits = 16
			}

			arg.scalars[i] = llvm.IntTypeInContext(l.ctx, bits)
		}
	}

	arg.kind = .Coerce
	arg.pieces = pieces
	arg.packed =
		pieces == 1 ? arg.scalars[0] : llvm.StructTypeInContext(l.ctx, &arg.scalars[0], 2, 0)
}

abi_lower_type :: proc(l: ^LLVM_Backend, type_id: Ir_Index, regs: ^Abi_Regs) -> (arg: Abi_Arg) {
	type := l.ir.types[type_id]

	arg.type = llvm_compile_type(l, type_id)

	#partial switch type.tag {
	case .Struct:
		if l.abi != .None {
			abi_lower_struct(l, type_id, regs, &arg)
		}

	case .Float:
		regs.sses -= 1

	case .Slice:
		regs.ints -= 2

	case .Bool:
		arg.extension = "zeroext"
		regs.ints -= 1

	case .Signed_Int:
		if type.a < 32 && l.abi != .Win64 {
			arg.extension = "signext"
		}

		regs.ints -= 1

	case .Unsigned_Int:
		if type.a < 32 && l.abi != .Win64 {
			arg.extension = "zeroext"
		}

		regs.ints -= 1

	case .Single_Pointer, .Multi_Pointer:
		regs.ints -= 1
	}

	return
}

abi_lower_function :: proc(l: ^LLVM_Backend, type_id: Ir_Index) -> (abi: Abi_Function) {
	type := l.ir.types[type_id]

	pointer := llvm.PointerTypeInContext(l.ctx, 0)

	llvm_params: [dynamic]llvm.TypeRef
	defer delete(llvm_params)

	// a returned struct comes back in at most RAX:RDX or XMM0:XMM1
	return_regs := Abi_Regs{2, 2}

	abi.ret = abi_lower_type(l, type.b, &return_regs)

	return_type := abi.ret.type

	regs := Abi_Regs{6, 8}

	switch abi.ret.kind {
	case .Direct:
		if abi.ret.extension != nil {
			append(&abi.attrs, Abi_Attr{0, abi_enum_attr(l, abi.ret.extension)})
		}

	case .Coerce:
		return_type = abi.ret.packed

	case .Indirect:
		// hidden first parameter: pointer to the caller's return slot
		return_type = llvm.VoidTypeInContext(l.ctx)

		append(&llvm_params, pointer)
		append(&abi.attrs, Abi_Attr{1, abi_type_attr(l, "sret", abi.ret.type)})

		regs.ints -= 1
	}

	param_count := int(l.ir.extra[type.a])

	abi.params = make([]Abi_Arg, param_count)

	for i in 0 ..< param_count {
		param := abi_lower_type(l, l.ir.extra[type.a + 1 + Ir_Index(i)], &regs)

		abi.params[i] = param

		switch param.kind {
		case .Direct:
			append(&llvm_params, param.type)

			if param.extension != nil {
				append(
					&abi.attrs,
					Abi_Attr{u32(len(llvm_params)), abi_enum_attr(l, param.extension)},
				)
			}

		case .Coerce:
			for scalar in param.scalars[:param.pieces] {
				append(&llvm_params, scalar)
			}

		case .Indirect:
			append(&llvm_params, pointer)

			// System V copies the struct onto the stack, Win64 passes a pointer to a copy
			if l.abi == .Sys_V {
				append(
					&abi.attrs,
					Abi_Attr{u32(len(llvm_params)), abi_type_attr(l, "byval", param.type)},
				)
			}
		}
	}

	abi.type = llvm.FunctionType(return_type, raw_data(llvm_params), u32(len(llvm_params)), 0)

	return
}

// Entry block alloca, aligned for both the type it holds and the type it is accessed as
abi_slot :: proc(l: ^LLVM_Backend, slot_type, access_type: llvm.TypeRef) -> llvm.ValueRef {
	ip := llvm.GetInsertBlock(l.builder)

	entry := llvm.GetEntryBasicBlock(l.function)
	first := llvm.GetFirstInstruction(entry)

	if first != nil {
		llvm.PositionBuilderBefore(l.builder, first)
	} else {
		llvm.PositionBuilderAtEnd(l.builder, entry)
	}

	slot := llvm.BuildAlloca(l.builder, slot_type, "")

	llvm.SetAlignment(
		slot,
		max(
			llvm.ABIAlignmentOfType(l.data_layout, slot_type),
			llvm.ABIAlignmentOfType(l.data_layout, access_type),
		),
	)

	llvm.PositionBuilderAtEnd(l.builder, ip)

	return slot
}

abi_call :: proc(
	l: ^LLVM_Backend,
	abi: Abi_Function,
	callee: llvm.ValueRef,
	args: []llvm.ValueRef,
) -> llvm.ValueRef {
	lowered: [dynamic]llvm.ValueRef
	defer delete(lowered)

	return_slot: llvm.ValueRef

	if abi.ret.kind == .Indirect {
		return_slot = abi_slot(l, abi.ret.type, abi.ret.type)

		append(&lowered, return_slot)
	}

	for param, i in abi.params {
		switch param.kind {
		case .Direct:
			append(&lowered, args[i])

		case .Coerce:
			// Allocate storage for the original aggregate.
			slot := abi_slot(l, param.type, param.packed)

			llvm.BuildStore(l.builder, args[i], slot)

			// Read its representation using the ABI coercion type.
			packed := llvm.BuildLoad2(l.builder, param.packed, slot, "")

			if param.pieces == 1 {
				append(&lowered, packed)
			} else {
				append(&lowered, llvm.BuildExtractValue(l.builder, packed, 0, ""))

				append(&lowered, llvm.BuildExtractValue(l.builder, packed, 1, ""))
			}

		case .Indirect:
			slot := abi_slot(l, param.type, param.type)

			llvm.BuildStore(l.builder, args[i], slot)

			append(&lowered, slot)
		}
	}

	call := llvm.BuildCall2(l.builder, abi.type, callee, raw_data(lowered), u32(len(lowered)), "")

	for attr in abi.attrs {
		llvm.AddCallSiteAttribute(call, attr.index, attr.attr)
	}

	result := call

	switch abi.ret.kind {
	case .Direct:

	case .Coerce:
		slot := abi_slot(l, abi.ret.type, abi.ret.packed)

		llvm.BuildStore(l.builder, call, slot)

		result = llvm.BuildLoad2(l.builder, abi.ret.type, slot, "")

	case .Indirect:
		result = llvm.BuildLoad2(l.builder, abi.ret.type, return_slot, "")
	}

	return result
}
