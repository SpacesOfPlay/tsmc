// builtins.mc — the standard library surface.
//
// builtins_install runs after vm_init: creates the well-known
// prototypes, wires the constructors, registers natives. Natives
// root intermediate GC values on the heap's root stack (mark/reset)
// or by storing them into an already-rooted container immediately
// after allocation.

import vec;
import str;
import map;
import value;
import gc;
import atom;
import object;
import ustr;
import bigint;
import vm;
import math;
import file;
import deflate;
import inflate;
import net;
import os_time;
import prof;
import uefi_host;
import tls_native;
import tls_chain;
import tsmc_plugin_abi;
import plugin;
import "tls/picotls.mc";   // cifra SHA-384/512 for the crypto module's digests
import "wasm_host.mc";


private VM* as_vm(void* p) {
    return cast(VM*, p);
}

private bool bi_nullish(Value v) {
    return value_is_null(v) || value_is_undefined(v);
}

private Value arg_at(Value* args, i32 argc, i32 i) {
    if i < argc { return *(args + i); }
    return value_undefined();
}

private str sview(Value v) {
    return gc_string_view(value_as_string(v));
}

private Value new_str(VM* vm, str s) {
    GcString* g = gc_new_string(&vm.heap, s);
    return value_cell(&g.head);
}

private i32 to_int_arg(Value v) {
    f64 d = js_to_number(v);
    if d != d { return 0; }
    return cast(i32, cast(i64, d));
}

// ToIntegerOrInfinity truncated toward zero and saturated to the i32 range.
// A plain (i32) cast of +/-Infinity or an out-of-range magnitude overflows
// (Infinity casts to 0), which silently corrupts a length-relative index —
// e.g. slice(1, Infinity) would compute end 0 and return nothing. Saturating
// lets the subsequent clamp-to-length do the right thing. Only for indices
// that are later clamped against a length, never for allocation sizes.
private i32 to_int_sat(Value v) {
    f64 d = js_to_number(v);
    if d != d { return 0; }
    if d >= 2147483647.0 { return 2147483647; }
    if d <= -2147483648.0 { return -2147483648; }
    return cast(i32, cast(i64, d));
}

private u32 bi_atom(VM* vm, str name) {
    return atom_intern(&vm.atoms, name);
}

// One UTF-8 sequence at byte `i` into `*cp`; returns how many bytes it took.
// Mirrors bi_utf8_encode.
private i32 bi_utf8_decode(str s, i32 i, u32* cp) {
    u32 c = cast(u32, *(s.data + i));
    *cp = c;
    if c < 0x80 { return 1; }
    if (c & 0xE0) == 0xC0 && i + 1 < s.len {
        *cp = ((c & 0x1F) << 6) | cast(u32, *(s.data + i + 1) & 0x3F);
        return 2;
    }
    if (c & 0xF0) == 0xE0 && i + 2 < s.len {
        *cp = ((c & 0x0F) << 12) | (cast(u32, *(s.data + i + 1) & 0x3F) << 6)
            | cast(u32, *(s.data + i + 2) & 0x3F);
        return 3;
    }
    if i + 3 < s.len {
        *cp = ((c & 0x07) << 18) | (cast(u32, *(s.data + i + 1) & 0x3F) << 12)
            | (cast(u32, *(s.data + i + 2) & 0x3F) << 6) | cast(u32, *(s.data + i + 3) & 0x3F);
        return 4;
    }
    return 1;
}

private i32 bi_utf8_encode(u8* dst, u32 cp) {
    if cp < 0x80 {
        *dst = cast(u8, cp);
        return 1;
    }
    if cp < 0x800 {
        *dst = cast(u8, 0xC0 | (cp >> 6));
        *(dst + 1) = cast(u8, 0x80 | (cp & 0x3F));
        return 2;
    }
    if cp < 0x10000 {
        *dst = cast(u8, 0xE0 | (cp >> 12));
        *(dst + 1) = cast(u8, 0x80 | ((cp >> 6) & 0x3F));
        *(dst + 2) = cast(u8, 0x80 | (cp & 0x3F));
        return 3;
    }
    *dst = cast(u8, 0xF0 | (cp >> 18));
    *(dst + 1) = cast(u8, 0x80 | ((cp >> 12) & 0x3F));
    *(dst + 2) = cast(u8, 0x80 | ((cp >> 6) & 0x3F));
    *(dst + 3) = cast(u8, 0x80 | (cp & 0x3F));
    return 4;
}

// --- Object ---------------------------------------------------------------

// ToObject: an object is itself, a primitive is a fresh wrapper carrying
// it, and nothing else can be converted. The wrapper inherits from the
// prototype the primitive already reports, so its methods find the value
// through %prim.
private Value js_to_object(VM* vm, Value v) {
    if value_is_object(v) || value_is_function(v) || value_is_native(v) { return v; }
    if value_is_undefined(v) || value_is_null(v) {
        vm_throw_error(vm, ERR_TYPE, "cannot convert undefined or null to an object");
        return value_undefined();
    }
    Value protov = proto_of_value(vm, v);
    JsObject* proto = value_is_object(protov) ? value_as_object(protov) : null;
    vm_push(vm, v);
    JsObject* o = js_new_object(&vm.heap, proto);
    vm_push(vm, value_cell(&o.head));
    if value_is_string(v) {
        box_string_into(vm, o, v);
    } else {
        set_wrapped_prim(vm, o, v);
    }
    vm_pop(vm);
    vm_pop(vm);
    return value_cell(&o.head);
}

private Value nat_object_ctor(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value v = arg_at(args, argc, 0);
    if value_is_undefined(v) || value_is_null(v) {
        JsObject* o = js_new_object(&vm.heap, vm.object_proto);
        return value_cell(&o.head);
    }
    return js_to_object(vm, v);
}

private Value nat_object_keys(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* arr = vm_own_keys(vm, arg_at(args, argc, 0));
    return value_cell(&arr.head);
}

// Enumerable string keys of a proxy (via the ownKeys trap) paired with their
// trapped values — the shared path for Object.values/entries/assign so a
// proxy source is never read as its (empty) own props.
private JsObject* proxy_enum_keys(VM* vm, Value ov) {
    return vm_own_keys(vm, ov);
}

private Value nat_object_values(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* arr = js_new_array(&vm.heap, vm.array_proto);
    i32 rm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, value_cell(&arr.head));
    Value ov = arg_at(args, argc, 0);
    if value_is_object(ov) && (value_as_object(ov).obj_flags & OBJF_PROXY) != 0 {
        JsObject* keys = proxy_enum_keys(vm, ov);
        gc_root(&vm.heap, value_cell(&keys.head));
        for i32 i = 0; i < keys.elen; i++ {
            Value kv = js_array_get(keys, i);
            Value pv;
            ignore vm_get_prop_value(vm, ov, atom_intern(&vm.atoms, sview(kv)), &pv);
            js_array_set(arr, i, pv);
        }
        gc_root_reset(&vm.heap, rm);
        return value_cell(&arr.head);
    }
    if value_is_object(ov) {
        JsObject* o = value_as_object(ov);
        i32 n = 0;
        if (o.obj_flags & OBJF_ARRAY) != 0 {
            for i32 i = 0; i < o.elen; i++ {
                if !js_array_has(o, i) { continue; }
                js_array_set(arr, n, js_array_get(o, i));
                n++;
            }
        } else if (o.obj_flags & OBJF_TYPEDARRAY) != 0 {
            i32 len = ta_len(vm, o);
            for i32 i = 0; i < len; i++ {
                js_array_set(arr, n, vm_ta_get(vm, o, i));
                n++;
            }
        }
        vm_props_order(vm, &o.props);
        for i32 i = 0; i < o.props.len; i++ {
            if !prop_enumerable(vm, o.props.items + i) { continue; }
            Value pv = (o.props.items + i).val;
            if value_is_accessor(pv) {
                if !vm_get_prop_value(vm, ov, (o.props.items + i).key, &pv) {
                    gc_root_reset(&vm.heap, rm);
                    return value_undefined();
                }
            }
            js_array_set(arr, n, pv);
            n++;
        }
    }
    gc_root_reset(&vm.heap, rm);
    return value_cell(&arr.head);
}

private Value nat_object_entries(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* arr = js_new_array(&vm.heap, vm.array_proto);
    i32 rm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, value_cell(&arr.head));
    Value ov = arg_at(args, argc, 0);
    if value_is_object(ov) && (value_as_object(ov).obj_flags & OBJF_PROXY) != 0 {
        JsObject* keys = proxy_enum_keys(vm, ov);
        gc_root(&vm.heap, value_cell(&keys.head));
        for i32 i = 0; i < keys.elen; i++ {
            Value kv = js_array_get(keys, i);
            Value pv;
            ignore vm_get_prop_value(vm, ov, atom_intern(&vm.atoms, sview(kv)), &pv);
            JsObject* pair = js_new_array(&vm.heap, vm.array_proto);
            js_array_set(arr, i, value_cell(&pair.head));
            js_array_set(pair, 0, kv);
            js_array_set(pair, 1, pv);
        }
        gc_root_reset(&vm.heap, rm);
        return value_cell(&arr.head);
    }
    if value_is_object(ov) {
        JsObject* o = value_as_object(ov);
        i32 n = 0;
        if (o.obj_flags & OBJF_ARRAY) != 0 {
            for i32 i = 0; i < o.elen; i++ {
                if !js_array_has(o, i) { continue; }
                JsObject* pair = js_new_array(&vm.heap, vm.array_proto);
                js_array_set(arr, n, value_cell(&pair.head));
                string s = format("{}", i);
                Value ks = new_str(vm, s);
                free(s);
                js_array_set(pair, 0, ks);
                js_array_set(pair, 1, js_array_get(o, i));
                n++;
            }
        } else if (o.obj_flags & OBJF_TYPEDARRAY) != 0 {
            i32 len = ta_len(vm, o);
            for i32 i = 0; i < len; i++ {
                JsObject* pair = js_new_array(&vm.heap, vm.array_proto);
                js_array_set(arr, n, value_cell(&pair.head));
                string s = format("{}", i);
                Value ks = new_str(vm, s);
                free(s);
                js_array_set(pair, 0, ks);
                js_array_set(pair, 1, vm_ta_get(vm, o, i));
                n++;
            }
        }
        vm_props_order(vm, &o.props);
        for i32 i = 0; i < o.props.len; i++ {
            if !prop_enumerable(vm, o.props.items + i) { continue; }
            u32 pk = (o.props.items + i).key;
            Value pv = (o.props.items + i).val;
            if value_is_accessor(pv) {
                if !vm_get_prop_value(vm, ov, pk, &pv) {
                    gc_root_reset(&vm.heap, rm);
                    return value_undefined();
                }
            }
            JsObject* pair = js_new_array(&vm.heap, vm.array_proto);
            js_array_set(arr, n, value_cell(&pair.head));
            Value ks = new_str(vm, atom_name(&vm.atoms, pk));
            js_array_set(pair, 0, ks);
            js_array_set(pair, 1, pv);
            n++;
        }
    }
    gc_root_reset(&vm.heap, rm);
    return value_cell(&arr.head);
}

private Value nat_object_assign(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value tv = arg_at(args, argc, 0);
    if value_is_function(tv) || value_is_native(tv) {
        // a function is an object too: its own properties take the sources'
        for i32 s = 1; s < argc; s++ {
            Value sv2 = *(args + s);
            if !value_is_object(sv2) { continue; }
            JsObject* src = value_as_object(sv2);
            vm_props_order(vm, &src.props);
            for i32 i = 0; i < src.props.len; i++ {
                if !prop_copyable(vm, src.props.items + i) { continue; }
                u32 pk = (src.props.items + i).key;
                Value pv = (src.props.items + i).val;
                if value_is_accessor(pv) && !vm_get_prop_value(vm, sv2, pk, &pv) { return value_undefined(); }
                if !vm_set_prop_value(vm, tv, pk, pv) { return value_undefined(); }
            }
        }
        return tv;
    }
    if value_is_null(tv) || value_is_undefined(tv) {
        vm_throw_error(vm, ERR_TYPE, "Cannot convert undefined or null to object");
        return value_undefined();
    }
    if !value_is_object(tv) { return tv; }
    JsObject* t = value_as_object(tv);
    for i32 s = 1; s < argc; s++ {
        Value sv2 = *(args + s);
        if !value_is_object(sv2) { continue; }
        JsObject* src = value_as_object(sv2);
        if src == t { continue; }
        if (src.obj_flags & OBJF_PROXY) != 0 {
            // a proxy source: copy its enumerable keys through the get trap
            JsObject* keys = proxy_enum_keys(vm, sv2);
            i32 krm = gc_root_mark(&vm.heap);
            gc_root(&vm.heap, value_cell(&keys.head));
            for i32 i = 0; i < keys.elen; i++ {
                Value kv = js_array_get(keys, i);
                u32 pk = atom_intern(&vm.atoms, sview(kv));
                Value pv;
                ignore vm_get_prop_value(vm, sv2, pk, &pv);
                js_set_prop(t, pk, pv);
            }
            gc_root_reset(&vm.heap, krm);
            continue;
        }
        if (src.obj_flags & OBJF_ARRAY) != 0 && (t.obj_flags & OBJF_ARRAY) != 0 {
            for i32 i = 0; i < src.elen; i++ {
                js_array_set(t, i, js_array_get(src, i));
            }
        }
        vm_props_order(vm, &src.props);
        for i32 i = 0; i < src.props.len; i++ {
            if !prop_copyable(vm, src.props.items + i) { continue; }
            u32 pk = (src.props.items + i).key;
            Value pv = (src.props.items + i).val;
            if value_is_accessor(pv) {
                if !vm_get_prop_value(vm, sv2, pk, &pv) { return value_undefined(); }
            }
            // assign goes through [[Set]], so a setter on the target (or its
            // prototype) runs; object spread defines instead and does not
            if !vm_set_prop_value(vm, tv, pk, pv) { return value_undefined(); }
        }
    }
    return tv;
}

private Value nat_object_create(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value pv = arg_at(args, argc, 0);
    JsObject* proto = null;
    if value_is_object(pv) { proto = value_as_object(pv); }
    JsObject* o = js_new_object(&vm.heap, proto);
    Value ov = value_cell(&o.head);
    // a second argument is a property-descriptor map, applied as defineProperties
    Value props = arg_at(args, argc, 1);
    if !value_is_undefined(props) {
        i32 rm = gc_root_mark(&vm.heap);
        gc_root(&vm.heap, ov);
        Value[2] a2 = { ov, props };
        ignore nat_object_defineproperties(vmp, callee, thisv, &a2[0], 2);
        gc_root_reset(&vm.heap, rm);
        if vm.has_pending { return value_undefined(); }
    }
    return ov;
}

private Value proto_cell(JsObject* p) {
    return p != null ? value_cell(&p.head) : value_null();
}

// What a value inherits from. A primitive reports its wrapper's prototype,
// which is what boxing it would give; a Set, Map or generator has one too,
// even though none of them is a plain object.
private Value proto_of_value(VM* vm, Value v) {
    if value_is_object(v) {
        JsObject* o = value_as_object(v);
        // a proxy keeps no prototype of its own; its target's is the answer
        // (a getPrototypeOf trap is consulted by Object.getPrototypeOf, which
        // has somewhere to report a throw)
        if (o.obj_flags & OBJF_PROXY) != 0 {
            return proto_of_value(vm, cast(JsProxy*, o).target);
        }
        return proto_cell(o.proto);
    }
    if value_is_map(v) { return proto_cell(value_as_map(v).proto); }
    if value_is_generator(v) {
        return proto_cell(value_as_generator(v).is_async ? vm.async_generator_proto : vm.generator_proto);
    }
    if value_is_function(v) {
        // an explicitly set [[Prototype]] (parent ctor or plain object / null),
        // else the default Function.prototype
        Value fp = value_as_function(v).fproto;
        if value_is_function(fp) || value_is_native(fp) || value_is_object(fp) { return fp; }
        if value_is_null(fp) { return value_null(); }
        return proto_cell(vm.function_proto);
    }
    if value_is_native(v) {
        // the native error constructors inherit from Error, as TypeError's [[Prototype]] is Error
        NativeFn f = value_as_native(v).fun;
        if f == &nat_typeerror_ctor || f == &nat_rangeerror_ctor || f == &nat_referror_ctor || f == &nat_syntaxerror_ctor
            || f == &nat_evalerror_ctor || f == &nat_urierror_ctor || f == &nat_aggregateerror_ctor {
            Value e;
            if vm_get_prop_value(vm, value_cell(&vm.global_obj.head), bi_atom(vm, "Error"), &e) && value_is_native(e) { return e; }
        }
        return proto_cell(vm.function_proto);
    }
    if value_is_string(v) { return proto_cell(vm.string_proto); }
    if value_is_symbol(v) { return proto_cell(vm.symbol_proto); }
    if value_is_bigint(v) { return proto_cell(vm.bigint_proto); }
    if value_is_bool(v) { return proto_cell(vm.boolean_proto); }
    if value_is_int(v) || value_is_number(v) { return proto_cell(vm.number_proto); }
    return value_null();
}

private Value nat_object_getproto(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value ov = arg_at(args, argc, 0);
    if bi_nullish(ov) {
        vm_throw_error(vm, ERR_TYPE, "Object.getPrototypeOf called on null or undefined");
        return value_undefined();
    }
    // a proxy answers through its getPrototypeOf trap, target's chain otherwise
    if value_is_object(ov) && (value_as_object(ov).obj_flags & OBJF_PROXY) != 0 {
        JsProxy* p = cast(JsProxy*, value_as_object(ov));
        Value trap = proxy_trap_fn(vm, p, "getPrototypeOf");
        if vm.has_pending { return value_undefined(); }
        if value_is_callable(trap) {
            i32 rmp = gc_root_mark(&vm.heap);
            noinit Value[1] ca;
            ca[0] = p.target;
            Value r = vm_call_value(vm, trap, p.handler, &ca[0], 1);
            gc_root_reset(&vm.heap, rmp);
            return r;
        }
        noinit Value[1] ta;
        ta[0] = p.target;
        return nat_object_getproto(vmp, callee, thisv, &ta[0], 1);
    }
    return proto_of_value(vm, ov);
}

// Object.prototype.isPrototypeOf: is the receiver anywhere on the argument's
// prototype chain? A primitive argument has no chain to walk, so false, and
// so is the receiver itself, which is not on its own chain.
private Value nat_is_prototype_of(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value v = arg_at(args, argc, 0);
    // a non-object argument is answered before the receiver is looked at; an
    // object one means ToObject(this), which a nullish receiver cannot do
    if !value_is_reference(v) { return value_bool(false); }
    if bi_nullish(thisv) {
        vm_throw_error(vm, ERR_TYPE, "isPrototypeOf called on null or undefined");
        return value_undefined();
    }
    if !value_is_cell(thisv) { return value_bool(false); }
    GcCell* want = value_as_cell(thisv);
    Value cur = proto_of_value(vm, v);
    i32 guard = 0;
    while guard < 100000 {
        guard++;
        if !value_is_cell(cur) { return value_bool(false); }
        if value_as_cell(cur) == want { return value_bool(true); }
        cur = proto_of_value(vm, cur);
    }
    return value_bool(false);
}

// All own string-keyed property names, enumerable or not (arrays add
// their indices and "length").
private Value nat_object_getownnames(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    // a proxy answers through its ownKeys trap, which vm_own_keys drives
    if as_proxy(arg_at(args, argc, 0)) != null {
        JsObject* keys = vm_own_keys(vm, arg_at(args, argc, 0));
        return value_cell(&keys.head);
    }
    JsObject* arr = js_new_array(&vm.heap, vm.array_proto);
    i32 rm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, value_cell(&arr.head));
    Value ov = arg_at(args, argc, 0);
    PropList* props = value_props(ov);
    bool is_arr = value_is_object(ov) && (value_as_object(ov).obj_flags & OBJF_ARRAY) != 0;
    if props != null {
        i32 n = 0;
        if is_arr {
            JsObject* o = value_as_object(ov);
            for i32 i = 0; i < o.elen; i++ {
                if !js_array_has(o, i) { continue; }
                string s = format("{}", i);
                Value ks = new_str(vm, s);
                free(s);
                js_array_set(arr, n, ks);
                n++;
            }
        }
        // functions list their synthesized length/name first
        if value_is_callable(ov) {
            js_array_set(arr, n, new_str(vm, "length"));
            n++;
            js_array_set(arr, n, new_str(vm, "name"));
            n++;
        }
        // all own string keys, enumerable or not, minus symbols and the
        // engine's %-internal slots
        vm_props_order(vm, props);
        for i32 i = 0; i < props.len; i++ {
            u32 key = (props.items + i).key;
            if (key & 0x80000000) != 0 { continue; }
            str nm = atom_name(&vm.atoms, key);
            if nm.len > 0 && *(nm.data) == '%' { continue; }
            js_array_set(arr, n, new_str(vm, nm));
            n++;
        }
        if is_arr {
            js_array_set(arr, n, new_str(vm, "length"));
        }
    }
    gc_root_reset(&vm.heap, rm);
    return value_cell(&arr.head);
}

// The mirror of getOwnPropertyNames: own symbol-keyed properties only.
private Value nat_object_getownsymbols(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* arr = js_new_array(&vm.heap, vm.array_proto);
    i32 rm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, value_cell(&arr.head));
    PropList* props = value_props(arg_at(args, argc, 0));
    if props != null {
        i32 n = 0;
        for i32 i = 0; i < props.len; i++ {
            u32 key = (props.items + i).key;
            if (key & 0x80000000) == 0 { continue; }
            js_array_set(arr, n, atom_to_key(vm, key));
            n++;
        }
    }
    gc_root_reset(&vm.heap, rm);
    return value_cell(&arr.head);
}

// `report` says a refusal is the caller's answer rather than an error.
private bool set_proto_core(void* vmp, Value* args, i32 argc, bool report) {
    VM* vmp2 = as_vm(vmp);
    Value ov = arg_at(args, argc, 0);
    Value pv = arg_at(args, argc, 1);
    JsProxy* px = as_proxy(ov);
    if px != null {
        Value trap = proxy_trap_fn(vmp2, px, "setPrototypeOf");
        if vmp2.has_pending { return false; }
        if value_is_callable(trap) {
            i32 rmx = gc_root_mark(&vmp2.heap);
            noinit Value[2] ca;
            ca[0] = px.target;
            ca[1] = pv;
            Value r = vm_call_value(vmp2, trap, px.handler, &ca[0], 2);
            gc_root_reset(&vmp2.heap, rmx);
            if vmp2.has_pending { return false; }
            if js_truthy(r) { return true; }
            if !report {
                vm_throw_error(vmp2, ERR_TYPE, "proxy refused to set the prototype");
            }
            return false;
        }
        noinit Value[2] ta;
        ta[0] = px.target;
        ta[1] = pv;
        return set_proto_core(vmp, &ta[0], 2, report);
    }
    if value_is_object(ov) {
        JsObject* o = value_as_object(ov);
        // setting the prototype it already has changes nothing, so it is
        // allowed even where a change would not be
        bool same = value_is_null(pv) ? o.proto == null
            : value_is_object(pv) && value_as_object(pv) == o.proto;
        if !same && (o.obj_flags & OBJF_NONEXT) != 0 {
            if !report {
                vm_throw_error(as_vm(vmp), ERR_TYPE,
                    "cannot change the prototype of a non-extensible object");
            }
            return false;
        }
        if value_is_object(pv) {
            gc_barrier(&o.head, pv);
            js_set_proto(o, value_as_object(pv));
        } else if value_is_null(pv) {
            js_set_proto(o, null);
        }
    } else if value_is_function(ov) {
        // a function's [[Prototype]] is stored inline; accept a plain object,
        // another callable, or null (undefined means "unchanged").
        if value_is_object(pv) || value_is_function(pv) || value_is_native(pv) {
            gc_barrier(value_as_cell(ov), pv);
            value_as_function(ov).fproto = pv;
        } else if value_is_null(pv) {
            value_as_function(ov).fproto = value_null();
        }
    }
    return true;
}

private Value nat_object_setproto(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    ignore set_proto_core(vmp, args, argc, false);
    return arg_at(args, argc, 0);
}

// `obj.__proto__` — the accessor form of Object.get/setPrototypeOf, defined on
// Object.prototype so it reaches anything inheriting from it.
private Value nat_proto_get(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    Value[1] a = { thisv };
    return nat_object_getproto(vmp, callee, value_undefined(), &a[0], 1);
}

private Value nat_proto_set(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    Value[2] a = { thisv, arg_at(args, argc, 0) };
    ignore nat_object_setproto(vmp, callee, value_undefined(), &a[0], 2);
    return value_undefined();
}

// Annex B accessors. __defineGetter__ and __defineSetter__ build the
// descriptor the specification names — enumerable and configurable, unlike
// defineProperty's defaults — and hand it to defineProperty, so the proxy
// trap and the attribute rules are the ones already written.
private Value annexb_define(void* vmp, Value thisv, Value* args, i32 argc, bool is_get) {
    VM* vm = as_vm(vmp);
    Value ov = js_to_object(vm, thisv);
    if vm.has_pending { return value_undefined(); }
    Value accessor = arg_at(args, argc, 1);
    if !value_is_callable(accessor) {
        vm_throw_error(vm, ERR_TYPE, is_get
            ? "Object.prototype.__defineGetter__: Expecting function"
            : "Object.prototype.__defineSetter__: Expecting function");
        return value_undefined();
    }
    i32 rm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, ov);
    JsObject* d = js_new_object(&vm.heap, vm.object_proto);
    Value dv = value_cell(&d.head);
    gc_root(&vm.heap, dv);
    js_set_prop(d, bi_atom(vm, is_get ? "get" : "set"), accessor);
    js_set_prop(d, bi_atom(vm, "enumerable"), value_bool(true));
    js_set_prop(d, bi_atom(vm, "configurable"), value_bool(true));
    noinit Value[3] a;
    a[0] = ov;
    a[1] = arg_at(args, argc, 0);
    a[2] = dv;
    ignore nat_object_defineproperty(vmp, value_undefined(), value_undefined(), &a[0], 3);
    gc_root_reset(&vm.heap, rm);
    return value_undefined();
}

// __lookupGetter__ and __lookupSetter__ walk the prototype chain for the
// first own property of that name; an accessor answers with its half, a data
// property answers undefined and stops the walk.
private Value annexb_lookup(void* vmp, Value thisv, Value* args, i32 argc, bool want_get) {
    VM* vm = as_vm(vmp);
    Value ov = js_to_object(vm, thisv);
    if vm.has_pending { return value_undefined(); }
    i32 rm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, ov);
    Value key = arg_at(args, argc, 0);
    gc_root(&vm.heap, key);
    Value out = value_undefined();
    while !value_is_undefined(ov) && !value_is_null(ov) {
        noinit Value[2] a;
        a[0] = ov;
        a[1] = key;
        Value desc = nat_object_getownpropdesc(vmp, value_undefined(), value_undefined(), &a[0], 2);
        if vm.has_pending { break; }
        if !value_is_undefined(desc) {
            gc_root(&vm.heap, desc);
            ignore vm_get_prop_value(vm, desc, bi_atom(vm, want_get ? "get" : "set"), &out);
            break;
        }
        noinit Value[1] pa;
        pa[0] = ov;
        ov = nat_object_getproto(vmp, value_undefined(), value_undefined(), &pa[0], 1);
        if vm.has_pending { break; }
        gc_root(&vm.heap, ov);
    }
    gc_root_reset(&vm.heap, rm);
    if vm.has_pending { return value_undefined(); }
    return out;
}

private Value nat_define_getter(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return annexb_define(vmp, thisv, args, argc, true);
}

private Value nat_define_setter(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return annexb_define(vmp, thisv, args, argc, false);
}

private Value nat_lookup_getter(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return annexb_lookup(vmp, thisv, args, argc, true);
}

private Value nat_lookup_setter(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return annexb_lookup(vmp, thisv, args, argc, false);
}

// True if ov has an own or inherited property named `name`.
private bool desc_has(VM* vm, Value ov, str name) {
    if !value_is_object(ov) { return false; }
    u32 a = atom_intern(&vm.atoms, name);
    JsObject* o = value_as_object(ov);
    while o != null {
        if props_entry(&o.props, a) != null { return true; }
        o = o.proto;
    }
    return false;
}

// The refusal a definition can meet: an error for Object.defineProperty, a
// false answer for Reflect.defineProperty.
private bool def_refused(VM* vm, i32 rm, bool report, str msg) {
    gc_root_reset(&vm.heap, rm);
    if !report { vm_throw_error(vm, ERR_TYPE, msg); }
    return false;
}

// `report` says a refusal is the caller's answer rather than an error.
// Returns whether the property was defined.
private bool define_property_core(void* vmp, Value* args, i32 argc, bool report) {
    VM* vm = as_vm(vmp);
    Value ov = arg_at(args, argc, 0);
    // The receiver's own-property table: objects, functions, and natives each
    // carry one. Proxies trap; only objects can be proxies.
    PropList* props = null;
    if value_is_function(ov) {
        props = &value_as_function(ov).props;
    } else if value_is_native(ov) {
        props = &value_as_native(ov).props;
    } else if value_is_object(ov) {
        JsObject* o = value_as_object(ov);
        if (o.obj_flags & OBJF_PROXY) != 0 {
            JsProxy* p = cast(JsProxy*, o);
            Value trap = proxy_trap_fn(vm, p, "defineProperty");
            if value_is_callable(trap) {
                i32 rmp = gc_root_mark(&vm.heap);
                noinit Value[3] ca;
                ca[0] = p.target;
                ca[1] = arg_at(args, argc, 1);
                ca[2] = arg_at(args, argc, 2);
                Value tr = vm_call_value(vm, trap, p.handler, &ca[0], 3);
                gc_root_reset(&vm.heap, rmp);
                if vm.has_pending { return false; }
                return js_truthy(tr);
            }
            // default: defineProperty(target, key, desc)
            noinit Value[3] ca;
            ca[0] = p.target;
            ca[1] = arg_at(args, argc, 1);
            ca[2] = arg_at(args, argc, 2);
            return define_property_core(vmp, &ca[0], 3, report);
        }
        props = &o.props;
    } else {
        vm_throw_error(vm, ERR_TYPE, "Object.defineProperty called on non-object");
        return false;
    }
    i32 rm = gc_root_mark(&vm.heap);
    // a Symbol is a valid property key, so take the reflection key path
    // rather than a plain ToString (which throws on a Symbol)
    str sk;
    u32 key = reflect_key(vm, arg_at(args, argc, 1), &sk);
    if vm.has_pending { gc_root_reset(&vm.heap, rm); return false; }
    Value desc = arg_at(args, argc, 2);
    if !value_is_object(desc) {
        gc_root_reset(&vm.heap, rm);
        vm_throw_error(vm, ERR_TYPE, "property description must be an object");
        return false;
    }
    Value tmp0;

    // A descriptor is either data or accessor, never both.
    bool wants_accessor = desc_has(vm, desc, "get") || desc_has(vm, desc, "set");
    if wants_accessor && (desc_has(vm, desc, "value") || desc_has(vm, desc, "writable")) {
        gc_root_reset(&vm.heap, rm);
        vm_throw_error(vm, ERR_TYPE, "descriptor cannot be both data and accessor");
        return false;
    }

    // A module namespace object takes no definition: its names are the
    // module's exports, and their attributes are not the caller's to set.
    if value_is_object(ov) && (value_as_object(ov).obj_flags & OBJF_MODULE_NS) != 0 {
        return def_refused(vm, rm, report,
            "cannot define a property of a module namespace object");
    }
    // start from the existing attributes, or all-false for a new property
    Prop* existing = props_entry(props, key);
    u8 flags = existing != null ? existing.flags : 0;

    if existing == null {
        // a new property needs an extensible object
        if value_is_object(ov) && (value_as_object(ov).obj_flags & OBJF_NONEXT) != 0 {
            return def_refused(vm, rm, report,
                "cannot define property on a non-extensible object");
        }
    } else if (existing.flags & PROP_CONFIGURABLE) == 0 {
        // A non-configurable property admits almost no change: only turning a
        // writable data property read-only, or rewriting its value while it is
        // still writable. A descriptor that restates what the property has
        // is allowed, as ValidateAndApplyPropertyDescriptor allows it: a
        // library that reads every own descriptor and defines them again
        // (axios's freezeMethods over a function's prototype) relies on it.
        bool bad = false;
        if desc_has(vm, desc, "configurable") {
            ignore vm_get_prop_value(vm, desc, bi_atom(vm, "configurable"), &tmp0);
            if js_truthy(tmp0) { bad = true; }
        }
        if desc_has(vm, desc, "enumerable") {
            ignore vm_get_prop_value(vm, desc, bi_atom(vm, "enumerable"), &tmp0);
            if js_truthy(tmp0) != ((existing.flags & PROP_ENUMERABLE) != 0) { bad = true; }
        }
        bool generic = !wants_accessor && !desc_has(vm, desc, "value") && !desc_has(vm, desc, "writable");
        bool was_accessor = value_is_accessor(existing.val);
        if !generic && wants_accessor != was_accessor { bad = true; }
        else if !generic && was_accessor {
            // the same getter and setter, or halves left out
            JsAccessor* was = value_as_accessor(existing.val);
            if desc_has(vm, desc, "get") {
                ignore vm_get_prop_value(vm, desc, bi_atom(vm, "get"), &tmp0);
                if !js_strict_eq(tmp0, was.get) { bad = true; }
            }
            if desc_has(vm, desc, "set") {
                ignore vm_get_prop_value(vm, desc, bi_atom(vm, "set"), &tmp0);
                if !js_strict_eq(tmp0, was.set) { bad = true; }
            }
        } else if !generic && (existing.flags & PROP_WRITABLE) == 0 {
            if desc_has(vm, desc, "writable") {
                ignore vm_get_prop_value(vm, desc, bi_atom(vm, "writable"), &tmp0);
                if js_truthy(tmp0) { bad = true; }
            }
            if desc_has(vm, desc, "value") {
                ignore vm_get_prop_value(vm, desc, bi_atom(vm, "value"), &tmp0);
                if !js_strict_eq(tmp0, existing.val) { bad = true; }
            }
        }
        if bad {
            return def_refused(vm, rm, report, "cannot redefine non-configurable property");
        }
    }

    Value tmp;
    if desc_has(vm, desc, "enumerable") {
        ignore vm_get_prop_value(vm, desc, bi_atom(vm, "enumerable"), &tmp);
        if js_truthy(tmp) { flags = flags | PROP_ENUMERABLE; }
        else { flags = flags & cast(u8, ~PROP_ENUMERABLE); }
    }
    if desc_has(vm, desc, "configurable") {
        ignore vm_get_prop_value(vm, desc, bi_atom(vm, "configurable"), &tmp);
        if js_truthy(tmp) { flags = flags | PROP_CONFIGURABLE; }
        else { flags = flags & cast(u8, ~PROP_CONFIGURABLE); }
    }

    Value stored;
    if desc_has(vm, desc, "get") || desc_has(vm, desc, "set") {
        // a half the descriptor leaves out keeps what the property had, so
        // defining the getter and the setter in two steps lands one accessor
        Value g = value_undefined();
        Value s = value_undefined();
        if existing != null && value_is_accessor(existing.val) {
            JsAccessor* was = value_as_accessor(existing.val);
            g = was.get;
            s = was.set;
        }
        if desc_has(vm, desc, "get") {
            ignore vm_get_prop_value(vm, desc, bi_atom(vm, "get"), &tmp);
            g = value_is_callable(tmp) ? tmp : value_undefined();
        }
        if desc_has(vm, desc, "set") {
            ignore vm_get_prop_value(vm, desc, bi_atom(vm, "set"), &tmp);
            s = value_is_callable(tmp) ? tmp : value_undefined();
        }
        JsAccessor* ac = js_new_accessor(&vm.heap);
        gc_barrier(&ac.head, g);
        ac.get = g;
        gc_barrier(&ac.head, s);
        ac.set = s;
        stored = value_cell(&ac.head);
        flags = flags & cast(u8, ~PROP_WRITABLE);
    } else {
        Value val = value_undefined();
        if existing != null && !value_is_accessor(existing.val) { val = existing.val; }
        // a descriptor with neither a value nor writable is generic: an
        // accessor keeps its getter and setter and only the attributes move
        if existing != null && value_is_accessor(existing.val)
            && !desc_has(vm, desc, "value") && !desc_has(vm, desc, "writable") {
            val = existing.val;
        }
        if desc_has(vm, desc, "value") { ignore vm_get_prop_value(vm, desc, bi_atom(vm, "value"), &val); }
        if desc_has(vm, desc, "writable") {
            ignore vm_get_prop_value(vm, desc, bi_atom(vm, "writable"), &tmp);
            if js_truthy(tmp) { flags = flags | PROP_WRITABLE; }
            else { flags = flags & cast(u8, ~PROP_WRITABLE); }
        }
        stored = val;
    }
    props_set_desc(props, key, stored, flags);
    gc_root_reset(&vm.heap, rm);
    return true;
}

private Value nat_object_defineproperty(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    ignore define_property_core(vmp, args, argc, false);
    return arg_at(args, argc, 0);
}

private Value nat_object_defineproperties(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value ov = arg_at(args, argc, 0);
    Value props = arg_at(args, argc, 1);
    // per-key defineProperty handles object/function/native receivers
    bool ok_target = value_is_object(ov) || value_is_function(ov) || value_is_native(ov);
    if !ok_target || !value_is_object(props) { return ov; }
    JsObject* p = value_as_object(props);
    // snapshot keys first; defining may reallocate the source table
    i32 n = p.props.len;
    for i32 i = 0; i < n; i++ {
        Prop* pr = p.props.items + i;
        if !prop_enumerable(vm, pr) { continue; }
        u32 key = pr.key;
        Value d;
        if !vm_get_prop_value(vm, props, key, &d) { return value_undefined(); }
        i32 rm = gc_root_mark(&vm.heap);
        gc_root(&vm.heap, d);
        Value kstr = new_str(vm, atom_name(&vm.atoms, key));
        Value[3] a2 = { ov, kstr, d };
        ignore nat_object_defineproperty(vmp, callee, value_undefined(), &a2[0], 3);
        gc_root_reset(&vm.heap, rm);
        if vm.has_pending { return value_undefined(); }
    }
    return ov;
}

// Property-key value → atom for reflection APIs: Symbols map to their
// reserved id, everything else is ToString'd. An object is asked for a
// primitive first, since that primitive may itself be a Symbol. `sk`
// receives the string form (for the array index/length checks); it is
// left empty for symbols.
private u32 reflect_key(VM* vm, Value kv, str* sk) {
    if !value_is_primitive(kv) {
        Value prim;
        if vm_to_primitive(vm, kv, HINT_STRING, &prim) { kv = prim; }
    }
    if value_is_symbol(kv) {
        *sk = "";
        return value_as_symbol(kv).id;
    }
    vm_push(vm, kv);
    Value ks = js_to_string_value(vm, kv);
    vm_pop(vm);
    vm_push(vm, ks);
    u32 a = vm_atom_of_string(vm, value_as_string(ks));
    *sk = atom_name(&vm.atoms, a);
    vm_pop(vm);
    return a;
}

// A function's `length` and `name` are own properties synthesized from
// its template rather than stored. Returns true (with the value) for
// those keys on a callable, so reflection reports them like real props.
private bool fn_own_synth(VM* vm, Value ov, u32 key, Value* out) {
    if !value_is_callable(ov) { return false; }
    if key != vm.atom_length && key != vm.atom_name { return false; }
    if vm_fn_synth_hidden(vm, ov, key) { return false; }
    return vm_get_prop_value(vm, ov, key, out);
}

private Value nat_object_getownpropdesc(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value ov = arg_at(args, argc, 0);
    if value_is_object(ov) && (value_as_object(ov).obj_flags & OBJF_PROXY) != 0 {
        JsProxy* p = cast(JsProxy*, value_as_object(ov));
        Value keyv = arg_at(args, argc, 1);
        Value trap = proxy_trap_fn(vm, p, "getOwnPropertyDescriptor");
        noinit Value[2] ca;
        ca[0] = p.target;
        if value_is_callable(trap) {
            i32 rmp = gc_root_mark(&vm.heap);
            ca[1] = keyv;
            Value d = vm_call_value(vm, trap, p.handler, &ca[0], 2);
            gc_root_reset(&vm.heap, rmp);
            return d;
        }
        // default: getOwnPropertyDescriptor(target, key)
        ca[1] = keyv;
        return nat_object_getownpropdesc(vmp, callee, thisv, &ca[0], 2);
    }
    PropList* props = value_props(ov);
    if props == null { return value_undefined(); }
    i32 rm = gc_root_mark(&vm.heap);
    str kname;
    u32 key = reflect_key(vm, arg_at(args, argc, 1), &kname);
    if vm.has_pending { gc_root_reset(&vm.heap, rm); return value_undefined(); }

    // array index / length live outside the property table
    if value_is_object(ov) && (value_as_object(ov).obj_flags & OBJF_ARRAY) != 0 {
        JsObject* o = value_as_object(ov);
        bool is_len = str_equal(kname, "length");
        i32 idx = -1;
        if !is_len && kname.len > 0 {
            f64 nv = js_string_to_number(kname);
            i32 ni = cast(i32, nv);
            if cast(f64, ni) == nv && ni >= 0 && ni < o.elen { idx = ni; }
        }
        if is_len || idx >= 0 {
            JsObject* d = js_new_object(&vm.heap, vm.object_proto);
            gc_root(&vm.heap, value_cell(&d.head));
            Value dv = is_len ? value_int(o.elen) : js_array_get(o, idx);
            js_set_prop(d, bi_atom(vm, "value"), dv);
            js_set_prop(d, bi_atom(vm, "writable"), value_bool(true));
            js_set_prop(d, bi_atom(vm, "enumerable"), value_bool(!is_len));
            js_set_prop(d, bi_atom(vm, "configurable"), value_bool(!is_len));
            gc_root_reset(&vm.heap, rm);
            return value_cell(&d.head);
        }
    }

    Prop* pe = props_entry(props, key);
    if pe == null {
        // functions expose synthesized length/name
        Value fv;
        if fn_own_synth(vm, ov, key, &fv) {
            gc_root(&vm.heap, fv);
            JsObject* fd = js_new_object(&vm.heap, vm.object_proto);
            gc_root(&vm.heap, value_cell(&fd.head));
            js_set_prop(fd, bi_atom(vm, "value"), fv);
            js_set_prop(fd, bi_atom(vm, "writable"), value_bool(false));
            js_set_prop(fd, bi_atom(vm, "enumerable"), value_bool(false));
            js_set_prop(fd, bi_atom(vm, "configurable"), value_bool(true));
            gc_root_reset(&vm.heap, rm);
            return value_cell(&fd.head);
        }
        gc_root_reset(&vm.heap, rm);
        return value_undefined();
    }
    JsObject* d = js_new_object(&vm.heap, vm.object_proto);
    gc_root(&vm.heap, value_cell(&d.head));
    if value_is_accessor(pe.val) {
        JsAccessor* ac = value_as_accessor(pe.val);
        js_set_prop(d, bi_atom(vm, "get"), ac.get);
        js_set_prop(d, bi_atom(vm, "set"), ac.set);
    } else {
        js_set_prop(d, bi_atom(vm, "value"), pe.val);
        js_set_prop(d, bi_atom(vm, "writable"), value_bool((pe.flags & PROP_WRITABLE) != 0));
    }
    js_set_prop(d, bi_atom(vm, "enumerable"), value_bool((pe.flags & PROP_ENUMERABLE) != 0));
    js_set_prop(d, bi_atom(vm, "configurable"), value_bool((pe.flags & PROP_CONFIGURABLE) != 0));
    gc_root_reset(&vm.heap, rm);
    return value_cell(&d.head);
}

// Object.getOwnPropertyDescriptors(obj): a map of every own string key to its
// property descriptor, reusing the singular logic. Symbol-keyed properties are
// not included (matches getOwnPropertyNames enumeration).
private Value nat_object_getownpropdescs(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value ov = arg_at(args, argc, 0);
    i32 rm = gc_root_mark(&vm.heap);
    JsObject* result = js_new_object(&vm.heap, vm.object_proto);
    gc_root(&vm.heap, value_cell(&result.head));
    Value names = nat_object_getownnames(vmp, callee, thisv, args, argc);
    gc_root(&vm.heap, names);
    if value_is_object(names) {
        JsObject* arr = value_as_object(names);
        i32 n = arr.elen;
        for i32 i = 0; i < n; i++ {
            Value kv = js_array_get(arr, i);
            noinit Value[2] dargs;
            dargs[0] = ov;
            dargs[1] = kv;
            Value desc = nat_object_getownpropdesc(vmp, callee, thisv, &dargs[0], 2);
            if value_is_object(desc) {
                js_set_prop(result, atom_intern(&vm.atoms, sview(kv)), desc);
            }
        }
    }
    gc_root_reset(&vm.heap, rm);
    return value_cell(&result.head);
}

// Clears the given attribute bits from every own property.
private void object_lock_props(JsObject* o, u8 clear) {
    for i32 i = 0; i < o.props.len; i++ {
        Prop* pr = o.props.items + i;
        pr.flags = pr.flags & cast(u8, ~clear);
    }
}

private Value nat_object_freeze(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    Value ov = arg_at(args, argc, 0);
    if value_is_object(ov) {
        JsObject* o = value_as_object(ov);
        object_lock_props(o, PROP_WRITABLE | PROP_CONFIGURABLE);
        o.obj_flags = o.obj_flags | OBJF_NONEXT | OBJF_SEALED | OBJF_FROZEN;
    }
    return ov;
}

private Value nat_object_seal(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    Value ov = arg_at(args, argc, 0);
    if value_is_object(ov) {
        JsObject* o = value_as_object(ov);
        object_lock_props(o, PROP_CONFIGURABLE);
        o.obj_flags = o.obj_flags | OBJF_NONEXT | OBJF_SEALED;
    }
    return ov;
}

private Value nat_object_preventext(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    ignore prevent_extensions_of(as_vm(vmp), arg_at(args, argc, 0));
    return arg_at(args, argc, 0);
}

// All own data properties satisfy a predicate over cleared bits.
private bool object_all_locked(JsObject* o, u8 need_clear) {
    for i32 i = 0; i < o.props.len; i++ {
        if ((o.props.items + i).flags & need_clear) != 0 { return false; }
    }
    return true;
}

private Value nat_object_isfrozen(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    Value ov = arg_at(args, argc, 0);
    if !value_is_object(ov) { return value_bool(true); }
    JsObject* o = value_as_object(ov);
    if (o.obj_flags & OBJF_NONEXT) == 0 { return value_bool(false); }
    // elements carry no attributes, so an array leans on the object-level flag
    if o.elen > 0 && (o.obj_flags & OBJF_FROZEN) == 0 { return value_bool(false); }
    return value_bool(object_all_locked(o, PROP_WRITABLE | PROP_CONFIGURABLE));
}

private Value nat_object_issealed(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    Value ov = arg_at(args, argc, 0);
    if !value_is_object(ov) { return value_bool(true); }
    JsObject* o = value_as_object(ov);
    if (o.obj_flags & OBJF_NONEXT) == 0 { return value_bool(false); }
    if o.elen > 0 && (o.obj_flags & OBJF_SEALED) == 0 { return value_bool(false); }
    return value_bool(object_all_locked(o, PROP_CONFIGURABLE));
}

// A proxy trap that takes the target alone. `had` says the handler has one;
// without it the caller acts on the target instead.
private Value proxy_trap_target(VM* vm, JsProxy* p, str name, bool* had) {
    *had = false;
    Value trap = proxy_trap_fn(vm, p, name);
    if vm.has_pending || !value_is_callable(trap) { return value_undefined(); }
    *had = true;
    i32 rm = gc_root_mark(&vm.heap);
    noinit Value[1] ca;
    ca[0] = p.target;
    Value r = vm_call_value(vm, trap, p.handler, &ca[0], 1);
    gc_root_reset(&vm.heap, rm);
    return r;
}

// The proxy a value is, or null. Only objects can be proxies.
private JsProxy* as_proxy(Value v) {
    if value_is_object(v) && (value_as_object(v).obj_flags & OBJF_PROXY) != 0 {
        return cast(JsProxy*, value_as_object(v));
    }
    return null;
}

// [[IsExtensible]]: the trap when the handler has one, the target otherwise.
private bool is_extensible_of(VM* vm, Value ov) {
    JsProxy* p = as_proxy(ov);
    if p != null {
        bool had = false;
        Value r = proxy_trap_target(vm, p, "isExtensible", &had);
        if vm.has_pending { return false; }
        if had { return js_truthy(r); }
        return is_extensible_of(vm, p.target);
    }
    u8* fx = value_fn_nonext(ov);
    if fx != null { return *fx == 0; }
    if !value_is_object(ov) { return false; }
    return (value_as_object(ov).obj_flags & OBJF_NONEXT) == 0;
}

// [[PreventExtensions]]: the trap decides, or the target is closed.
private bool prevent_extensions_of(VM* vm, Value ov) {
    JsProxy* p = as_proxy(ov);
    if p != null {
        bool had = false;
        Value r = proxy_trap_target(vm, p, "preventExtensions", &had);
        if vm.has_pending { return false; }
        if had { return js_truthy(r); }
        return prevent_extensions_of(vm, p.target);
    }
    u8* fx = value_fn_nonext(ov);
    if fx != null { *fx = 1; }
    if value_is_object(ov) {
        JsObject* o = value_as_object(ov);
        o.obj_flags = o.obj_flags | OBJF_NONEXT;
    }
    return true;
}

private Value nat_object_isextensible(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return value_bool(is_extensible_of(as_vm(vmp), arg_at(args, argc, 0)));
}

// Own-property existence, shared by Object.prototype.hasOwnProperty and
// Object.hasOwn. Array elements and an array's `length`, typed-array indices,
// and a string's indices and `length` all live outside the property table, so
// each is checked explicitly. The key is resolved to an atom first, so a
// string-form index (arr["0"]) answers the same as the numeric one.
private bool own_prop_exists(VM* vm, Value ov, Value kv) {
    str sk;
    u32 a = reflect_key(vm, kv, &sk);
    if vm.has_pending { return false; }

    if value_is_object(ov) {
        JsObject* o = value_as_object(ov);
        if (o.obj_flags & OBJF_GLOBAL) != 0 {
            // a global binding is an own property of the global object
            if vm_global_exists(vm, a) { return true; }
        }
        if (o.obj_flags & OBJF_ARRAY) != 0 {
            if a == vm.atom_length { return true; }
            i32 idx = ta_atom_index(vm, a);
            if idx >= 0 { return js_array_has(o, idx); }
        } else if (o.obj_flags & OBJF_TYPEDARRAY) != 0 {
            i32 idx = ta_atom_index(vm, a);
            if idx >= 0 { return idx < ta_len(vm, o); }
        }
    } else if value_is_string(ov) {
        if a == vm.atom_length { return true; }
        i32 idx = ta_atom_index(vm, a);
        if idx >= 0 { return idx < value_as_string(ov).u16len; }
    }

    PropList* props = value_props(ov);
    if props != null && props_get(props, a) != null { return true; }
    Value fv;
    return fn_own_synth(vm, ov, a, &fv);
}

private Value nat_has_own(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    if bi_nullish(thisv) {
        // ToObject(this) has nothing to look the property up on -- but the key
        // is coerced first, so a key whose coercion throws does so instead
        str sk;
        ignore reflect_key(vm, arg_at(args, argc, 0), &sk);
        if vm.has_pending { return value_undefined(); }
        vm_throw_error(vm, ERR_TYPE, "hasOwnProperty called on null or undefined");
        return value_undefined();
    }
    return value_bool(own_prop_exists(vm, thisv, arg_at(args, argc, 0)));
}

// Object.prototype.propertyIsEnumerable: own AND enumerable.
private Value nat_property_is_enumerable(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value kv = arg_at(args, argc, 0);
    if bi_nullish(thisv) {
        // the key is coerced before the receiver, as in hasOwnProperty
        str sk0;
        ignore reflect_key(vm, kv, &sk0);
        if vm.has_pending { return value_undefined(); }
        vm_throw_error(vm, ERR_TYPE, "propertyIsEnumerable called on null or undefined");
        return value_undefined();
    }
    if value_is_object(thisv) && (value_as_object(thisv).obj_flags & OBJF_PROXY) != 0 {
        noinit Value[2] ca;
        ca[0] = thisv;
        ca[1] = kv;
        Value d = nat_object_getownpropdesc(vmp, callee, thisv, &ca[0], 2);
        if !value_is_object(d) { return value_bool(false); }
        Value en;
        ignore vm_get_prop_value(vm, d, bi_atom(vm, "enumerable"), &en);
        return value_bool(js_truthy(en));
    }
    str sk;
    u32 a = reflect_key(vm, kv, &sk);
    if vm.has_pending { return value_bool(false); }
    if value_is_object(thisv) && (value_as_object(thisv).obj_flags & OBJF_ARRAY) != 0 {
        i32 idx = ta_atom_index(vm, a);
        if idx >= 0 { return value_bool(js_array_has(value_as_object(thisv), idx)); }
    }
    if value_is_string(thisv) {
        // the characters of the boxed string are own and enumerable; length
        // is own but not, which the property table answers for
        i32 sidx = ta_atom_index(vm, a);
        if sidx >= 0 { return value_bool(sidx < value_as_string(thisv).u16len); }
    }
    PropList* props = value_props(thisv);
    if props == null { return value_bool(false); }
    Prop* pe = props_entry(props, a);
    if pe == null { return value_bool(false); }
    return value_bool((pe.flags & PROP_ENUMERABLE) != 0);
}

// True if `target` is on o's prototype chain (or is o's own proto).
private bool proto_chain_has(JsObject* o, JsObject* target) {
    if target == null { return false; }
    JsObject* c = o.proto;
    while c != null {
        if c == target { return true; }
        c = c.proto;
    }
    return false;
}

// Object.prototype.toString -> "[object <tag>]" with the correct builtin tag
// (Array/String/Number/.../Date/RegExp/Error), as many type-detection idioms
// depend on (e.g. `Object.prototype.toString.call(x) === '[object Array]'`).
// Object.prototype.valueOf: the receiver itself, so a plain object is its own
// primitive-conversion fallback.
private Value nat_object_valueof(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    if bi_nullish(thisv) {
        vm_throw_error(vm, ERR_TYPE, "valueOf called on null or undefined");
        return value_undefined();
    }
    return thisv;
}

private Value nat_object_tostring(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    str tag = "Object";
    if value_is_undefined(thisv) { tag = "Undefined"; }
    else if value_is_null(thisv) { tag = "Null"; }
    else if value_is_array(thisv) { tag = "Array"; }
    else if value_is_string(thisv) { tag = "String"; }
    else if value_is_number(thisv) { tag = "Number"; }
    else if value_is_bool(thisv) { tag = "Boolean"; }
    else if value_is_bigint(thisv) { tag = "BigInt"; }
    else if value_is_symbol(thisv) { tag = "Symbol"; }
    else if value_is_function(thisv) || value_is_native(thisv) {
        tag = "Function";
        // the four function kinds report themselves apart, which is how
        // `toString.call(f) === '[object AsyncFunction]'` detects one
        if value_is_function(thisv) {
            FnTemplate* ft = value_as_function(thisv).tmpl;
            if ft != null {
                if ft.is_gen && ft.is_async { tag = "AsyncGeneratorFunction"; }
                else if ft.is_gen { tag = "GeneratorFunction"; }
                else if ft.is_async { tag = "AsyncFunction"; }
            }
        }
    }
    else if value_is_object(thisv) {
        JsObject* o = value_as_object(thisv);
        if proto_chain_has(o, vm.regexp_proto) { tag = "RegExp"; }
        else if proto_chain_has(o, vm.date_proto) { tag = "Date"; }
        else if proto_chain_has(o, vm.error_protos[ERR_ERROR]) { tag = "Error"; }
        // a boxed primitive reports the wrapped type
        else if proto_chain_has(o, vm.string_proto) { tag = "String"; }
        else if proto_chain_has(o, vm.number_proto) { tag = "Number"; }
        else if proto_chain_has(o, vm.boolean_proto) { tag = "Boolean"; }
    }
    // A string-valued Symbol.toStringTag anywhere on the chain wins over the
    // builtin tag; this is how Map/Set/Promise/Math/JSON get theirs too.
    if !bi_nullish(thisv) {
        Value tv;
        if vm_get_prop_value(vm, thisv, vm_sym_to_string_tag_id(vm), &tv) && value_is_string(tv) {
            tag = sview(tv);
        }
    }
    str_buf sb;
    str_buf_init(&sb);
    str_buf_add(&sb, "[object ");
    str_buf_add(&sb, tag);
    str_buf_add(&sb, "]");
    Value r = new_str(vm, str_buf_to_str(&sb));
    str_buf_free(&sb);
    return r;
}

// --- Array ------------------------------------------------------------------

private JsObject* this_array(VM* vm, Value thisv) {
    if value_is_array(thisv) { return value_as_object(thisv); }
    vm_throw_error(vm, ERR_TYPE, "receiver is not an array");
    return null;
}

// Like this_array, but for the non-mutating methods: accepts any array-like
// receiver (an object with a numeric `length`) by materializing a real array
// from `length` + indexed reads. Real arrays are returned directly, so the
// common case is unchanged. Reads go through vm_get_prop_value, so the
// arguments object and `Array.prototype.slice.call(x)` work (and later a
// proxy's element reads trap). Only used by methods that do not mutate the
// receiver — mutating methods keep the strict this_array. Returns null (and
// throws) if the receiver is neither an array nor array-like. A materialized
// array is reachable from nothing, so the caller roots it before it
// allocates again.
private JsObject* this_arraylike(VM* vm, Value thisv) {
    if value_is_array(thisv) { return value_as_object(thisv); }
    // a string receiver is array-like too: Array.prototype.map.call('ab', f)
    if value_is_string(thisv) {
        str s = sview(thisv);
        i32 rm = gc_root_mark(&vm.heap);
        JsObject* a = js_new_array(&vm.heap, vm.array_proto);
        gc_root(&vm.heap, value_cell(&a.head));
        i32 off = 0;
        while off < s.len {
            i32 n;
            ignore utf8_decode(s, off, &n);
            str piece;
            piece.data = s.data + off;
            piece.len = n;
            Value ch = n == 1 && *piece.data < 128 ? vm_ascii_char(vm, *piece.data) : new_str(vm, piece);
            js_array_set(a, a.elen, ch);
            off += n;
        }
        gc_root_reset(&vm.heap, rm);
        return a;
    }
    if value_is_object(thisv) {
        Value lv;
        if vm_get_prop_value(vm, thisv, vm.atom_length, &lv) {
            f64 lf = js_to_number(lv);
            if lf >= 0.0 {
                i32 len = cast(i32, lf);
                i32 rm = gc_root_mark(&vm.heap);
                JsObject* a = js_new_array(&vm.heap, vm.array_proto);
                gc_root(&vm.heap, value_cell(&a.head));
                for i32 i = 0; i < len; i++ {
                    Value ev;
                    if !vm_get_prop_value(vm, thisv, index_atom(vm, i), &ev) { ev = value_undefined(); }
                    if vm.has_pending { gc_root_reset(&vm.heap, rm); return null; }
                    js_array_set(a, i, ev);
                }
                gc_root_reset(&vm.heap, rm);
                return a;
            }
        }
    }
    vm_throw_error(vm, ERR_TYPE, "receiver is not an array");
    return null;
}

private Value nat_array_ctor(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* arr = js_new_array(&vm.heap, vm.array_proto);
    if argc == 1 && value_is_number(*(args)) {
        i32 rm = gc_root_mark(&vm.heap);
        gc_root(&vm.heap, value_cell(&arr.head));
        f64 n = js_to_number(*(args));
        i32 ni = cast(i32, n);
        if cast(f64, ni) != n || ni < 0 {
            gc_root_reset(&vm.heap, rm);
            vm_throw_error(vm, ERR_RANGE, "invalid array length");
            return value_undefined();
        }
        js_array_set_length(arr, ni);
        gc_root_reset(&vm.heap, rm);
        return value_cell(&arr.head);
    }
    for i32 i = 0; i < argc; i++ {
        js_array_set(arr, i, *(args + i));
    }
    return value_cell(&arr.head);
}

// True iff v is an array, looking through any chain of proxies. This is the
// IsArray the spec uses, so Array.isArray and JSON serialization agree: a
// proxy wrapping an array serializes as an array.
private bool is_array_pierced(Value v) {
    while value_is_object(v) && (value_as_object(v).obj_flags & OBJF_PROXY) != 0 {
        v = cast(JsProxy*, value_as_object(v)).target;
    }
    return value_is_array(v);
}

private Value nat_array_isarray(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return value_bool(is_array_pierced(arg_at(args, argc, 0)));
}

private Value nat_array_of(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* arr = js_new_array(&vm.heap, vm.array_proto);
    for i32 i = 0; i < argc; i++ {
        js_array_set(arr, i, *(args + i));
    }
    return value_cell(&arr.head);
}

private Value nat_array_from(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value src = arg_at(args, argc, 0);
    Value fun = arg_at(args, argc, 1);
    JsObject* arr = js_new_array(&vm.heap, vm.array_proto);
    i32 rm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, value_cell(&arr.head));
    if value_is_array(src) {
        JsObject* s = value_as_object(src);
        for i32 i = 0; i < s.elen; i++ {
            Value e = js_array_get(s, i);
            if value_is_callable(fun) {
                Value[2] cargs = { e, value_int(i) };
                e = vm_call_value(vm, fun, arg_at(args, argc, 2), &cargs[0], 2);
                if vm.has_pending {
                    gc_root_reset(&vm.heap, rm);
                    return value_undefined();
                }
            }
            js_array_set(arr, i, e);
        }
    } else if value_is_string(src) {
        // code-point iteration, applying the optional map function
        str s = sview(src);
        i32 off = 0;
        i32 idx = 0;
        while off < s.len {
            i32 n;
            ignore utf8_decode(s, off, &n);
            str one;
            one.data = s.data + off;
            one.len = n;
            Value cs = new_str(vm, one);
            if value_is_callable(fun) {
                gc_root(&vm.heap, cs);
                Value[2] cargs = { cs, value_int(idx) };
                cs = vm_call_value(vm, fun, arg_at(args, argc, 2), &cargs[0], 2);
                if vm.has_pending {
                    gc_root_reset(&vm.heap, rm);
                    return value_undefined();
                }
            }
            js_array_set(arr, idx, cs);
            off += n;
            idx++;
        }
    } else if value_is_object(src) || value_is_map(src) || value_is_generator(src) {
        // iterable protocol (Set, Map, generators, custom iterables) or
        // an array-like with a length property
        Value itfn;
        if vm_get_prop_value(vm, src, vm_sym_iterator_id(vm), &itfn) && value_is_callable(itfn) {
            Value iter;
            if !vm_get_iterator(vm, src, &iter) {
                gc_root_reset(&vm.heap, rm);
                return value_undefined();
            }
            gc_root(&vm.heap, iter);
            i32 n = 0;
            while true {
                Value val;
                bool done;
                if !vm_iter_next(vm, iter, &val, &done) {
                    gc_root_reset(&vm.heap, rm);
                    return value_undefined();
                }
                if done { break; }
                gc_root(&vm.heap, val);
                if value_is_callable(fun) {
                    Value[2] cargs = { val, value_int(n) };
                    val = vm_call_value(vm, fun, arg_at(args, argc, 2), &cargs[0], 2);
                    if vm.has_pending {
                        gc_root_reset(&vm.heap, rm);
                        return value_undefined();
                    }
                }
                js_array_set(arr, n, val);
                n++;
            }
        } else {
            // array-like: read length and indexed elements
            Value lenv;
            i32 len = 0;
            if vm_get_prop_value(vm, src, vm.atom_length, &lenv) && value_is_number(lenv) {
                len = to_int_arg(lenv);
            }
            for i32 i = 0; i < len; i++ {
                Value e;
                string ks = format("{}", i);
                u32 ka = atom_intern(&vm.atoms, ks);
                free(ks);
                ignore vm_get_prop_value(vm, src, ka, &e);
                if value_is_callable(fun) {
                    Value[2] cargs = { e, value_int(i) };
                    e = vm_call_value(vm, fun, arg_at(args, argc, 2), &cargs[0], 2);
                    if vm.has_pending {
                        gc_root_reset(&vm.heap, rm);
                        return value_undefined();
                    }
                }
                js_array_set(arr, i, e);
            }
        }
    }
    gc_root_reset(&vm.heap, rm);
    return value_cell(&arr.head);
}

// --- generic mutating Array methods ----------------------------------------
// The spec defines the mutating Array methods over `this` in terms of
// Get/Set/Delete, so they must also work on an array-like or a Proxy (whose
// traps then fire, which is what immer's array drafts rely on). A real array
// keeps the direct element-storage fast path below; anything else that is an
// object routes through these helpers. A non-object receiver still gets the
// loud refusal from this_array.

private bool needs_generic_array(Value thisv) {
    return !value_is_array(thisv) && value_is_object(thisv);
}

private i32 al_length(VM* vm, Value recv) {
    Value lv;
    if !vm_get_prop_value(vm, recv, vm.atom_length, &lv) { return 0; }
    f64 lf = js_to_number(lv);
    if lf != lf || lf < 0.0 { return 0; }
    if lf > 2147483647.0 { return 2147483647; }
    return cast(i32, lf);
}

private void al_set_length(VM* vm, Value recv, i32 n) {
    ignore vm_set_prop_value(vm, recv, vm.atom_length, value_int(n));
}

private Value al_get(VM* vm, Value recv, i32 i) {
    Value v;
    if !vm_get_prop_value(vm, recv, index_atom(vm, i), &v) { return value_undefined(); }
    return v;
}

private void al_set(VM* vm, Value recv, i32 i, Value v) {
    ignore vm_set_prop_value(vm, recv, index_atom(vm, i), v);
}

private void al_del(VM* vm, Value recv, i32 i) {
    ignore vm_delete_prop_value(vm, recv, index_atom(vm, i));
}

private Value arr_push_generic(VM* vm, Value recv, Value* args, i32 argc) {
    i32 len = al_length(vm, recv);
    for i32 i = 0; i < argc; i++ {
        al_set(vm, recv, len, *(args + i));
        if vm.has_pending { return value_undefined(); }
        len++;
    }
    al_set_length(vm, recv, len);
    return value_int(len);
}

private Value arr_pop_generic(VM* vm, Value recv) {
    i32 len = al_length(vm, recv);
    if len == 0 {
        al_set_length(vm, recv, 0);
        return value_undefined();
    }
    Value v = al_get(vm, recv, len - 1);
    if vm.has_pending { return value_undefined(); }
    al_del(vm, recv, len - 1);
    al_set_length(vm, recv, len - 1);
    return v;
}

private Value arr_shift_generic(VM* vm, Value recv) {
    i32 len = al_length(vm, recv);
    if len == 0 {
        al_set_length(vm, recv, 0);
        return value_undefined();
    }
    Value first = al_get(vm, recv, 0);
    for i32 i = 1; i < len; i++ {
        al_set(vm, recv, i - 1, al_get(vm, recv, i));
        if vm.has_pending { return value_undefined(); }
    }
    al_del(vm, recv, len - 1);
    al_set_length(vm, recv, len - 1);
    return first;
}

private Value arr_unshift_generic(VM* vm, Value recv, Value* args, i32 argc) {
    i32 len = al_length(vm, recv);
    for i32 i = len - 1; i >= 0; i-- {
        al_set(vm, recv, i + argc, al_get(vm, recv, i));
        if vm.has_pending { return value_undefined(); }
    }
    for i32 i = 0; i < argc; i++ {
        al_set(vm, recv, i, *(args + i));
        if vm.has_pending { return value_undefined(); }
    }
    al_set_length(vm, recv, len + argc);
    return value_int(len + argc);
}

private Value arr_reverse_generic(VM* vm, Value recv) {
    i32 len = al_length(vm, recv);
    for i32 i = 0; i < len / 2; i++ {
        i32 j = len - 1 - i;
        Value a = al_get(vm, recv, i);
        Value b = al_get(vm, recv, j);
        al_set(vm, recv, i, b);
        al_set(vm, recv, j, a);
        if vm.has_pending { return value_undefined(); }
    }
    return recv;
}

private Value arr_fill_generic(VM* vm, Value recv, Value* args, i32 argc) {
    i32 len = al_length(vm, recv);
    Value v = arg_at(args, argc, 0);
    i32 start = argc > 1 ? rel_index(to_int_sat(*(args + 1)), len) : 0;
    i32 end = argc > 2 && !value_is_undefined(*(args + 2))
        ? rel_index(to_int_sat(*(args + 2)), len) : len;
    for i32 i = start; i < end; i++ {
        al_set(vm, recv, i, v);
        if vm.has_pending { return value_undefined(); }
    }
    return recv;
}

private Value arr_splice_generic(VM* vm, Value recv, Value* args, i32 argc) {
    i32 len = al_length(vm, recv);
    i32 start = rel_index(argc > 0 ? to_int_sat(*(args)) : 0, len);
    i32 del = len - start;
    if argc > 1 {
        del = to_int_sat(*(args + 1));
        if del < 0 { del = 0; }
        if del > len - start { del = len - start; }
    }
    i32 n_items = argc > 2 ? argc - 2 : 0;

    i32 rm = gc_root_mark(&vm.heap);
    JsObject* removed = js_new_array(&vm.heap, vm.array_proto);
    gc_root(&vm.heap, value_cell(&removed.head));
    for i32 i = 0; i < del; i++ {
        js_array_set(removed, i, al_get(vm, recv, start + i));
        if vm.has_pending { gc_root_reset(&vm.heap, rm); return value_undefined(); }
    }
    if n_items < del {
        for i32 i = start; i < len - del; i++ {
            al_set(vm, recv, i + n_items, al_get(vm, recv, i + del));
        }
        for i32 i = len - del + n_items; i < len; i++ { al_del(vm, recv, i); }
    } else if n_items > del {
        for i32 i = len - del - 1; i >= start; i-- {
            al_set(vm, recv, i + n_items, al_get(vm, recv, i + del));
        }
    }
    for i32 i = 0; i < n_items; i++ {
        al_set(vm, recv, start + i, *(args + 2 + i));
    }
    al_set_length(vm, recv, len - del + n_items);
    gc_root_reset(&vm.heap, rm);
    if vm.has_pending { return value_undefined(); }
    return value_cell(&removed.head);
}

private Value nat_arr_push(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    if needs_generic_array(thisv) { return arr_push_generic(vm, thisv, args, argc); }
    JsObject* a = this_array(vm, thisv);
    if a == null { return value_undefined(); }
    if argc > 0 && (a.obj_flags & OBJF_NONEXT) != 0 {
        vm_throw_error(vm, ERR_TYPE, "cannot add to a non-extensible array");
        return value_undefined();
    }
    for i32 i = 0; i < argc; i++ {
        js_array_set(a, a.elen, *(args + i));
    }
    return value_int(a.elen);
}

private Value nat_arr_pop(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    if needs_generic_array(thisv) { return arr_pop_generic(vm, thisv); }
    JsObject* a = this_array(vm, thisv);
    if a == null { return value_undefined(); }
    if a.elen == 0 { return value_undefined(); }
    Value v = js_array_get(a, a.elen - 1);
    a.elen--;
    return v;
}

private Value nat_arr_shift(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    if needs_generic_array(thisv) { return arr_shift_generic(vm, thisv); }
    JsObject* a = this_array(vm, thisv);
    if a == null { return value_undefined(); }
    if a.elen == 0 { return value_undefined(); }
    Value v = js_array_get(a, 0);
    for i32 i = 0; i + 1 < a.elen; i++ {
        *(a.elems + i) = *(a.elems + i + 1);
    }
    a.elen--;
    return v;
}

private Value nat_arr_unshift(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    if needs_generic_array(thisv) { return arr_unshift_generic(vm, thisv, args, argc); }
    JsObject* a = this_array(vm, thisv);
    if a == null { return value_undefined(); }
    i32 old = a.elen;
    if old > 0 {
        js_array_set(a, old + argc - 1, value_undefined());
        for i32 i = old - 1; i >= 0; i-- {
            *(a.elems + i + argc) = *(a.elems + i);
        }
    }
    for i32 i = 0; i < argc; i++ {
        js_array_set(a, i, *(args + i));
    }
    return value_int(a.elen);
}

// Negative-tolerant range clamp shared by slice-style methods.
private i32 rel_index(i32 v, i32 len) {
    if v < 0 {
        v += len;
        if v < 0 { v = 0; }
    }
    if v > len { v = len; }
    return v;
}

private Value nat_arr_copywithin(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* o = this_array(vm, thisv);
    if o == null { return value_undefined(); }
    i32 len = o.elen;
    i32 target = rel_index(argc > 0 ? to_int_sat(*(args)) : 0, len);
    i32 start = rel_index(argc > 1 ? to_int_sat(*(args + 1)) : 0, len);
    i32 end = len;
    if argc > 2 && !value_is_undefined(*(args + 2)) {
        end = rel_index(to_int_sat(*(args + 2)), len);
    }
    i32 count = end - start;
    if count > len - target { count = len - target; }
    if count > 0 {
        Value* tmp = alloc<Value>(count);
        for i32 i = 0; i < count; i++ { *(tmp + i) = js_array_get(o, start + i); }
        for i32 i = 0; i < count; i++ { js_array_set(o, target + i, *(tmp + i)); }
        free(tmp);
    }
    return thisv;
}

private Value nat_arr_slice(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* a = this_arraylike(vm, thisv);
    if a == null { return value_undefined(); }
    // a materialized array-like is reachable from nothing else
    i32 arm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, value_cell(&a.head));
    defer gc_root_reset(&vm.heap, arm);
    i32 start = rel_index(argc > 0 ? to_int_sat(*(args)) : 0, a.elen);
    i32 end = a.elen;
    if argc > 1 && !value_is_undefined(*(args + 1)) {
        end = rel_index(to_int_sat(*(args + 1)), a.elen);
    }
    JsObject* r = js_new_array(&vm.heap, vm.array_proto);
    i32 rm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, value_cell(&r.head));
    js_array_reserve(r, end > start ? end - start : 0);
    i32 n = 0;
    for i32 i = start; i < end; i++ {
        js_array_set(r, n, js_array_raw(a, i));   // preserve holes
        n++;
    }
    js_array_set_length(r, n);
    gc_root_reset(&vm.heap, rm);
    return value_cell(&r.head);
}

private Value nat_arr_splice(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    if needs_generic_array(thisv) { return arr_splice_generic(vm, thisv, args, argc); }
    JsObject* a = this_array(vm, thisv);
    if a == null { return value_undefined(); }
    i32 start = rel_index(argc > 0 ? to_int_sat(*(args)) : 0, a.elen);
    i32 del = a.elen - start;
    if argc > 1 {
        del = to_int_sat(*(args + 1));
        if del < 0 { del = 0; }
        if del > a.elen - start { del = a.elen - start; }
    }
    i32 n_items = argc > 2 ? argc - 2 : 0;
    JsObject* removed = js_new_array(&vm.heap, vm.array_proto);
    i32 rm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, value_cell(&removed.head));
    for i32 i = 0; i < del; i++ {
        js_array_set(removed, i, js_array_get(a, start + i));
    }
    i32 old_len = a.elen;
    i32 new_len = old_len - del + n_items;
    if n_items > del {
        js_array_set(a, new_len - 1, value_undefined());
        for i32 i = old_len - 1; i >= start + del; i-- {
            *(a.elems + i + n_items - del) = *(a.elems + i);
        }
    } else if n_items < del {
        for i32 i = start + del; i < old_len; i++ {
            *(a.elems + i - del + n_items) = *(a.elems + i);
        }
        a.elen = new_len;
    }
    for i32 i = 0; i < n_items; i++ {
        js_array_set(a, start + i, *(args + 2 + i));
    }
    gc_root_reset(&vm.heap, rm);
    return value_cell(&removed.head);
}

private Value nat_arr_concat(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    // concat does not spread a non-array `this` (IsConcatSpreadable): it is
    // the result's first element
    if value_is_null(thisv) || value_is_undefined(thisv) {
        vm_throw_error(vm, ERR_TYPE, "Array.prototype.concat called on null or undefined");
        return value_undefined();
    }
    i32 rm = gc_root_mark(&vm.heap);
    JsObject* a;
    if value_is_array(thisv) { a = value_as_object(thisv); }
    else {
        a = js_new_array(&vm.heap, vm.array_proto);
        gc_root(&vm.heap, value_cell(&a.head));
        js_array_set(a, 0, thisv);
    }
    JsObject* r = js_new_array(&vm.heap, vm.array_proto);
    gc_root(&vm.heap, value_cell(&r.head));
    i32 total = a.elen;
    for i32 s = 0; s < argc; s++ {
        Value av = *(args + s);
        total = total + (value_is_array(av) ? value_as_object(av).elen : 1);
    }
    js_array_reserve(r, total);
    i32 n = 0;
    for i32 i = 0; i < a.elen; i++ {
        js_array_set(r, n, js_array_raw(a, i));   // preserve holes
        n++;
    }
    for i32 s = 0; s < argc; s++ {
        Value v = *(args + s);
        if value_is_array(v) {
            JsObject* o = value_as_object(v);
            for i32 i = 0; i < o.elen; i++ {
                js_array_set(r, n, js_array_raw(o, i));
                n++;
            }
        } else {
            js_array_set(r, n, v);
            n++;
        }
    }
    js_array_set_length(r, n);
    gc_root_reset(&vm.heap, rm);
    return value_cell(&r.head);
}

private Value nat_arr_join(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* a = this_arraylike(vm, thisv);
    if a == null { return value_undefined(); }
    // a materialized array-like is reachable from nothing else
    i32 arm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, value_cell(&a.head));
    defer gc_root_reset(&vm.heap, arm);
    str sep = ",";
    i32 rm = gc_root_mark(&vm.heap);
    Value sepv = arg_at(args, argc, 0);
    if !value_is_undefined(sepv) {
        Value ss = js_to_string_value(vm, sepv);
        gc_root(&vm.heap, ss);
        sep = sview(ss);
    }
    str_buf sb;
    str_buf_init(&sb);
    for i32 i = 0; i < a.elen; i++ {
        if i > 0 { str_buf_add(&sb, sep); }
        Value e = js_array_get(a, i);
        if value_is_undefined(e) || value_is_null(e) { continue; }
        Value es = js_to_string_value(vm, e);
        gc_root(&vm.heap, es);
        str_buf_add(&sb, sview(es));
    }
    Value r = new_str(vm, str_buf_to_str(&sb));
    str_buf_free(&sb);
    gc_root_reset(&vm.heap, rm);
    return r;
}

private Value nat_arr_indexof(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* a = this_arraylike(vm, thisv);
    if a == null { return value_undefined(); }
    // a materialized array-like is reachable from nothing else
    i32 arm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, value_cell(&a.head));
    defer gc_root_reset(&vm.heap, arm);
    Value needle = arg_at(args, argc, 0);
    i32 start_at = argc > 1 ? rel_index(to_int_sat(*(args + 1)), a.elen) : 0;
    for i32 i = start_at; i < a.elen; i++ {
        if !js_array_has(a, i) { continue; }   // indexOf skips holes
        if js_strict_eq(js_array_get(a, i), needle) { return value_int(i); }
    }
    return value_int(-1);
}

private Value nat_arr_includes(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* a = this_arraylike(vm, thisv);
    if a == null { return value_undefined(); }
    // a materialized array-like is reachable from nothing else
    i32 arm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, value_cell(&a.head));
    defer gc_root_reset(&vm.heap, arm);
    Value needle = arg_at(args, argc, 0);
    // the optional second argument is where the search starts; negative counts
    // back from the end
    i32 begin = 0;
    if !value_is_undefined(arg_at(args, argc, 1)) {
        begin = to_int_sat(arg_at(args, argc, 1));
        if begin < 0 { begin = a.elen + begin; }
        if begin < 0 { begin = 0; }
    }
    for i32 i = begin; i < a.elen; i++ {
        Value e = js_array_get(a, i);
        if js_strict_eq(e, needle) { return value_bool(true); }
        // SameValueZero: NaN matches NaN
        if value_is_number(e) && value_is_number(needle) {
            f64 x = js_to_number(e);
            f64 y = js_to_number(needle);
            if x != x && y != y { return value_bool(true); }
        }
    }
    return value_bool(false);
}

// Shared iteration driver: mode selects map/filter/forEach/some/every/
// find/findIndex.
const i32 IT_MAP = 0;
const i32 IT_FILTER = 1;
const i32 IT_FOREACH = 2;
const i32 IT_SOME = 3;
const i32 IT_EVERY = 4;
const i32 IT_FIND = 5;
const i32 IT_FINDINDEX = 6;

private Value nat_arr_lastindexof(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* a = this_arraylike(vm, thisv);
    if a == null { return value_undefined(); }
    // a materialized array-like is reachable from nothing else
    i32 arm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, value_cell(&a.head));
    defer gc_root_reset(&vm.heap, arm);
    Value needle = arg_at(args, argc, 0);
    i32 start = a.elen - 1;
    if argc > 1 && !value_is_undefined(*(args + 1)) {
        i32 s = to_int_sat(*(args + 1));
        if s < 0 { s += a.elen; }
        if s < start { start = s; }
    }
    for i32 i = start; i >= 0; i-- {
        if !js_array_has(a, i) { continue; }   // skips holes, like indexOf
        if js_strict_eq(js_array_get(a, i), needle) { return value_int(i); }
    }
    return value_int(-1);
}

// A dense copy (holes become undefined) for the ES2023 copying methods.
private JsObject* arr_dense_copy(VM* vm, JsObject* a) {
    JsObject* r = js_new_array(&vm.heap, vm.array_proto);
    for i32 i = 0; i < a.elen; i++ {
        js_array_set(r, i, js_array_get(a, i));
    }
    return r;
}

private Value nat_arr_toreversed(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* a = this_arraylike(vm, thisv);
    if a == null { return value_undefined(); }
    // a materialized array-like is reachable from nothing else
    i32 arm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, value_cell(&a.head));
    defer gc_root_reset(&vm.heap, arm);
    JsObject* r = js_new_array(&vm.heap, vm.array_proto);
    i32 rm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, value_cell(&r.head));
    for i32 i = 0; i < a.elen; i++ {
        js_array_set(r, i, js_array_get(a, a.elen - 1 - i));
    }
    gc_root_reset(&vm.heap, rm);
    return value_cell(&r.head);
}

private Value nat_arr_with(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* a = this_arraylike(vm, thisv);
    if a == null { return value_undefined(); }
    // a materialized array-like is reachable from nothing else
    i32 arm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, value_cell(&a.head));
    defer gc_root_reset(&vm.heap, arm);
    i32 idx = to_int_arg(arg_at(args, argc, 0));
    if idx < 0 { idx += a.elen; }
    if idx < 0 || idx >= a.elen {
        vm_throw_error(vm, ERR_RANGE, "invalid index");
        return value_undefined();
    }
    JsObject* r = js_new_array(&vm.heap, vm.array_proto);
    i32 rm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, value_cell(&r.head));
    for i32 i = 0; i < a.elen; i++ {
        js_array_set(r, i, i == idx ? arg_at(args, argc, 1) : js_array_get(a, i));
    }
    gc_root_reset(&vm.heap, rm);
    return value_cell(&r.head);
}

private Value arr_iterate(VM* vm, Value thisv, Value* args, i32 argc, i32 mode) {
    JsObject* a = this_arraylike(vm, thisv);
    if a == null { return value_undefined(); }
    // a materialized array-like is reachable from nothing else
    i32 arm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, value_cell(&a.head));
    defer gc_root_reset(&vm.heap, arm);
    Value fun = arg_at(args, argc, 0);
    if !value_is_callable(fun) {
        vm_throw_error(vm, ERR_TYPE, "callback is not a function");
        return value_undefined();
    }
    JsObject* out = null;
    i32 rm = gc_root_mark(&vm.heap);
    if mode == IT_MAP || mode == IT_FILTER {
        out = js_new_array(&vm.heap, vm.array_proto);
        gc_root(&vm.heap, value_cell(&out.head));
        // map's result is as long as the source. A filter's is at most that,
        // and the guess stops at 1024 so one that keeps a handful out of very
        // many does not hold a slot per element it dropped -- past that, the
        // doubling it falls back to costs little against the work already done.
        i32 want = a.elen;
        if mode == IT_FILTER && want > 1024 { want = 1024; }
        js_array_reserve(out, want);
    }
    // find/findIndex visit holes as undefined; the rest skip them
    bool skip_holes = mode != IT_FIND && mode != IT_FINDINDEX;
    i32 n = 0;
    for i32 i = 0; i < a.elen; i++ {
        if skip_holes && !js_array_has(a, i) { continue; }
        Value e = js_array_get(a, i);
        Value[3] cargs = { e, value_int(i), thisv };
        // these methods take an optional thisArg for the callback
        Value r = vm_call_value(vm, fun, arg_at(args, argc, 1), &cargs[0], 3);
        if vm.has_pending {
            gc_root_reset(&vm.heap, rm);
            return value_undefined();
        }
        if mode == IT_MAP {
            js_array_set(out, i, r);
        } else if mode == IT_FILTER {
            if js_truthy(r) {
                js_array_set(out, n, e);
                n++;
            }
        } else if mode == IT_SOME {
            if js_truthy(r) {
                gc_root_reset(&vm.heap, rm);
                return value_bool(true);
            }
        } else if mode == IT_EVERY {
            if !js_truthy(r) {
                gc_root_reset(&vm.heap, rm);
                return value_bool(false);
            }
        } else if mode == IT_FIND {
            if js_truthy(r) {
                gc_root_reset(&vm.heap, rm);
                return e;
            }
        } else if mode == IT_FINDINDEX {
            if js_truthy(r) {
                gc_root_reset(&vm.heap, rm);
                return value_int(i);
            }
        }
    }
    // map preserves the source length, holes and all
    if mode == IT_MAP { js_array_set_length(out, a.elen); }
    gc_root_reset(&vm.heap, rm);
    if mode == IT_MAP || mode == IT_FILTER { return value_cell(&out.head); }
    if mode == IT_SOME { return value_bool(false); }
    if mode == IT_EVERY { return value_bool(true); }
    if mode == IT_FINDINDEX { return value_int(-1); }
    return value_undefined();
}

private Value nat_arr_map(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return arr_iterate(as_vm(vmp), thisv, args, argc, IT_MAP);
}
private Value nat_arr_filter(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return arr_iterate(as_vm(vmp), thisv, args, argc, IT_FILTER);
}
private Value nat_arr_foreach(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return arr_iterate(as_vm(vmp), thisv, args, argc, IT_FOREACH);
}
private Value nat_arr_some(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return arr_iterate(as_vm(vmp), thisv, args, argc, IT_SOME);
}
private Value nat_arr_every(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return arr_iterate(as_vm(vmp), thisv, args, argc, IT_EVERY);
}
private Value nat_arr_find(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return arr_iterate(as_vm(vmp), thisv, args, argc, IT_FIND);
}
private Value nat_arr_findindex(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return arr_iterate(as_vm(vmp), thisv, args, argc, IT_FINDINDEX);
}

private Value nat_arr_reduce(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* a = this_arraylike(vm, thisv);
    if a == null { return value_undefined(); }
    // a materialized array-like is reachable from nothing else
    i32 arm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, value_cell(&a.head));
    defer gc_root_reset(&vm.heap, arm);
    Value fun = arg_at(args, argc, 0);
    if !value_is_callable(fun) {
        vm_throw_error(vm, ERR_TYPE, "callback is not a function");
        return value_undefined();
    }
    i32 i = 0;
    Value acc;
    if argc > 1 {
        acc = *(args + 1);
    } else {
        // seed with the first present element (skip leading holes)
        while i < a.elen && !js_array_has(a, i) { i++; }
        if i >= a.elen {
            vm_throw_error(vm, ERR_TYPE, "reduce of empty array with no initial value");
            return value_undefined();
        }
        acc = js_array_get(a, i);
        i++;
    }
    i32 rm = gc_root_mark(&vm.heap);
    while i < a.elen {
        if !js_array_has(a, i) { i++; continue; }
        gc_root(&vm.heap, acc);
        Value[4] cargs = { acc, js_array_get(a, i), value_int(i), thisv };
        acc = vm_call_value(vm, fun, value_undefined(), &cargs[0], 4);
        gc_root_reset(&vm.heap, rm);
        if vm.has_pending { return value_undefined(); }
        i++;
    }
    return acc;
}

private Value nat_arr_reduceright(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* a = this_arraylike(vm, thisv);
    if a == null { return value_undefined(); }
    // a materialized array-like is reachable from nothing else
    i32 arm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, value_cell(&a.head));
    defer gc_root_reset(&vm.heap, arm);
    Value fun = arg_at(args, argc, 0);
    if !value_is_callable(fun) {
        vm_throw_error(vm, ERR_TYPE, "callback is not a function");
        return value_undefined();
    }
    i32 i = a.elen - 1;
    Value acc;
    if argc > 1 {
        acc = *(args + 1);
    } else {
        while i >= 0 && !js_array_has(a, i) { i--; }
        if i < 0 {
            vm_throw_error(vm, ERR_TYPE, "reduce of empty array with no initial value");
            return value_undefined();
        }
        acc = js_array_get(a, i);
        i--;
    }
    i32 rm = gc_root_mark(&vm.heap);
    while i >= 0 {
        if !js_array_has(a, i) { i--; continue; }
        gc_root(&vm.heap, acc);
        Value[4] cargs = { acc, js_array_get(a, i), value_int(i), thisv };
        acc = vm_call_value(vm, fun, value_undefined(), &cargs[0], 4);
        gc_root_reset(&vm.heap, rm);
        if vm.has_pending { return value_undefined(); }
        i--;
    }
    return acc;
}

private Value nat_arr_at(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* a = this_arraylike(vm, thisv);
    if a == null { return value_undefined(); }
    // a materialized array-like is reachable from nothing else
    i32 arm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, value_cell(&a.head));
    defer gc_root_reset(&vm.heap, arm);
    i32 i = to_int_arg(arg_at(args, argc, 0));
    if i < 0 { i += a.elen; }
    if i < 0 || i >= a.elen { return value_undefined(); }
    return js_array_get(a, i);
}

private Value nat_arr_findlast(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* a = this_arraylike(vm, thisv);
    if a == null { return value_undefined(); }
    // a materialized array-like is reachable from nothing else
    i32 arm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, value_cell(&a.head));
    defer gc_root_reset(&vm.heap, arm);
    Value fun = arg_at(args, argc, 0);
    if !value_is_callable(fun) {
        vm_throw_error(vm, ERR_TYPE, "callback is not a function");
        return value_undefined();
    }
    for i32 i = a.elen - 1; i >= 0; i-- {
        Value e = js_array_get(a, i);
        Value[3] ca = { e, value_int(i), thisv };
        Value r = vm_call_value(vm, fun, value_undefined(), &ca[0], 3);
        if vm.has_pending { return value_undefined(); }
        if js_truthy(r) { return e; }
    }
    return value_undefined();
}

private Value nat_arr_findlastindex(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* a = this_arraylike(vm, thisv);
    if a == null { return value_undefined(); }
    // a materialized array-like is reachable from nothing else
    i32 arm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, value_cell(&a.head));
    defer gc_root_reset(&vm.heap, arm);
    Value fun = arg_at(args, argc, 0);
    if !value_is_callable(fun) {
        vm_throw_error(vm, ERR_TYPE, "callback is not a function");
        return value_undefined();
    }
    for i32 i = a.elen - 1; i >= 0; i-- {
        Value e = js_array_get(a, i);
        Value[3] ca = { e, value_int(i), thisv };
        Value r = vm_call_value(vm, fun, value_undefined(), &ca[0], 3);
        if vm.has_pending { return value_undefined(); }
        if js_truthy(r) { return value_int(i); }
    }
    return value_int(0 - 1);
}

// Flattens one level (arrays only) into dst.
private void flatten_into(VM* vm, JsObject* src, JsObject* dst, i32 depth) {
    for i32 i = 0; i < src.elen; i++ {
        if !js_array_has(src, i) { continue; }   // flat drops holes
        Value e = js_array_get(src, i);
        if depth > 0 && value_is_array(e) {
            flatten_into(vm, value_as_object(e), dst, depth - 1);
        } else {
            js_array_set(dst, dst.elen, e);
        }
    }
}

private Value nat_arr_flat(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* a = this_arraylike(vm, thisv);
    if a == null { return value_undefined(); }
    // a materialized array-like is reachable from nothing else
    i32 arm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, value_cell(&a.head));
    defer gc_root_reset(&vm.heap, arm);
    i32 depth = argc > 0 && !value_is_undefined(*(args)) ? to_int_sat(*(args)) : 1;
    JsObject* out = js_new_array(&vm.heap, vm.array_proto);
    i32 rm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, value_cell(&out.head));
    flatten_into(vm, a, out, depth);
    gc_root_reset(&vm.heap, rm);
    return value_cell(&out.head);
}

private Value nat_arr_flatmap(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* a = this_arraylike(vm, thisv);
    if a == null { return value_undefined(); }
    // a materialized array-like is reachable from nothing else
    i32 arm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, value_cell(&a.head));
    defer gc_root_reset(&vm.heap, arm);
    Value fun = arg_at(args, argc, 0);
    if !value_is_callable(fun) {
        vm_throw_error(vm, ERR_TYPE, "callback is not a function");
        return value_undefined();
    }
    JsObject* out = js_new_array(&vm.heap, vm.array_proto);
    i32 rm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, value_cell(&out.head));
    for i32 i = 0; i < a.elen; i++ {
        Value[3] ca = { js_array_get(a, i), value_int(i), thisv };
        Value r = vm_call_value(vm, fun, value_undefined(), &ca[0], 3);
        if vm.has_pending { gc_root_reset(&vm.heap, rm); return value_undefined(); }
        gc_root(&vm.heap, r);
        if value_is_array(r) {
            JsObject* ro = value_as_object(r);
            for i32 j = 0; j < ro.elen; j++ {
                js_array_set(out, out.elen, js_array_get(ro, j));
            }
        } else {
            js_array_set(out, out.elen, r);
        }
    }
    gc_root_reset(&vm.heap, rm);
    return value_cell(&out.head);
}

private Value nat_arr_reverse(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    if needs_generic_array(thisv) { return arr_reverse_generic(vm, thisv); }
    JsObject* a = this_array(vm, thisv);
    if a == null { return value_undefined(); }
    i32 i = 0;
    i32 j = a.elen - 1;
    while i < j {
        Value t = *(a.elems + i);
        *(a.elems + i) = *(a.elems + j);
        *(a.elems + j) = t;
        i++;
        j--;
    }
    return thisv;
}

private Value nat_arr_fill(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    if needs_generic_array(thisv) { return arr_fill_generic(vm, thisv, args, argc); }
    JsObject* a = this_array(vm, thisv);
    if a == null { return value_undefined(); }
    Value v = arg_at(args, argc, 0);
    i32 start = argc > 1 ? rel_index(to_int_sat(*(args + 1)), a.elen) : 0;
    i32 end = argc > 2 ? rel_index(to_int_sat(*(args + 2)), a.elen) : a.elen;
    gc_barrier(&a.head, v);
    for i32 i = start; i < end; i++ {
        *(a.elems + i) = v;
    }
    return thisv;
}

// Insertion sort; comparator errors abort mid-sort like a throw would.
// One comparison for Array#sort: the comparator when there is one, the string
// forms otherwise. Undefined never reaches here -- it sorts last without being
// compared. A comparator that throws leaves has_pending set.
private f64 sort_cmp(VM* vm, Value cmp, bool has_cmp, Value x, Value y) {
    if has_cmp {
        noinit Value[2] cargs;
        cargs[0] = x;
        cargs[1] = y;
        Value r = vm_call_value(vm, cmp, value_undefined(), &cargs[0], 2);
        if vm.has_pending { return 0.0; }
        f64 d = js_to_number(r);
        // NaN, and both zeroes, mean "keep the order they were in"
        if d != d { return 0.0; }
        return d;
    }
    i32 rm = gc_root_mark(&vm.heap);
    Value sx = js_to_string_value(vm, x);
    gc_root(&vm.heap, sx);
    Value sy = js_to_string_value(vm, y);
    gc_root(&vm.heap, sy);
    f64 d = cast(f64, js_str_cmp(sview(sx), sview(sy)));
    gc_root_reset(&vm.heap, rm);
    return d;
}

// A bottom-up merge sort over `n` elements of `src`, using `dst` as the other
// half of the pair. Stable, because a merge takes from the left run unless the
// right element is strictly smaller, and n log n comparisons -- which is what
// matters when every comparison is a call into user code. Returns the buffer
// holding the result, or null if a comparator threw.
private Value* sort_merge(VM* vm, Value cmp, bool has_cmp, Value* src, Value* dst, i32 n) {
    i32 width = 1;
    while width < n {
        i32 i = 0;
        while i < n {
            i32 mid = i + width;
            i32 end = mid + width;
            if mid > n { mid = n; }
            if end > n { end = n; }
            i32 l = i;
            i32 r = mid;
            i32 k = i;
            while k < end {
                bool left = l < mid;
                if left && r < end {
                    f64 d = sort_cmp(vm, cmp, has_cmp, *(src + l), *(src + r));
                    if vm.has_pending { return null; }
                    left = d <= 0.0;
                }
                if left {
                    *(dst + k) = *(src + l);
                    l++;
                } else {
                    *(dst + k) = *(src + r);
                    r++;
                }
                k++;
            }
            i = end;
        }
        Value* swap = src;
        src = dst;
        dst = swap;
        width = width + width;
    }
    return src;
}

// Array#sort. The elements that take part are the ones that are there: a hole
// takes no part and ends up at the end, and undefined is held back and written
// after the sorted values without ever being handed to the comparator. The
// scratch buffers are arrays of their own, so the values in them stay reachable
// while a comparator runs.
private Value nat_arr_sort(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* a = this_array(vm, thisv);
    if a == null { return value_undefined(); }
    Value cmp = arg_at(args, argc, 0);
    bool has_cmp = value_is_callable(cmp);
    if !has_cmp && !value_is_undefined(cmp) {
        vm_throw_error(vm, ERR_TYPE,
            "the comparison function must be either a function or undefined");
        return value_undefined();
    }
    i32 n = a.elen;
    if n < 2 { return thisv; }

    i32 rm = gc_root_mark(&vm.heap);
    JsObject* src = js_new_array(&vm.heap, vm.array_proto);
    gc_root(&vm.heap, value_cell(&src.head));
    JsObject* dst = js_new_array(&vm.heap, vm.array_proto);
    gc_root(&vm.heap, value_cell(&dst.head));
    i32 count = 0;
    i32 undefs = 0;
    for i32 i = 0; i < n; i++ {
        if !js_array_has(a, i) { continue; }
        Value v = *(a.elems + i);
        if value_is_undefined(v) {
            undefs++;
            continue;
        }
        js_array_set(src, count, v);
        count++;
    }
    if count > 1 {
        js_array_set(dst, count - 1, value_undefined());   // the same room
        Value* res = sort_merge(vm, cmp, has_cmp, src.elems, dst.elems, count);
        if res == null {
            gc_root_reset(&vm.heap, rm);
            return value_undefined();
        }
        // a comparator may have shrunk the array under us; write what fits
        for i32 i = 0; i < count && i < a.elen; i++ { gc_barrier(&a.head, *(res + i)); *(a.elems + i) = *(res + i); }
    } else if count == 1 && a.elen > 0 {
        *(a.elems) = *(src.elems);
    }
    for i32 i = count; i < count + undefs && i < a.elen; i++ {
        *(a.elems + i) = value_undefined();
    }
    for i32 i = count + undefs; i < n && i < a.elen; i++ {
        *(a.elems + i) = value_hole();
    }
    gc_root_reset(&vm.heap, rm);
    return thisv;
}

// toSpliced(start, deleteCount, ...items): splice against a copy, leaving the
// receiver untouched.
private Value nat_arr_tospliced(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* a = this_arraylike(vm, thisv);
    if a == null { return value_undefined(); }
    // a materialized array-like is reachable from nothing else
    i32 arm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, value_cell(&a.head));
    defer gc_root_reset(&vm.heap, arm);
    i32 len = a.elen;
    i32 start = argc > 0 ? to_int_sat(*(args)) : 0;
    if start < 0 { start = len + start; }
    if start < 0 { start = 0; }
    if start > len { start = len; }
    i32 del = len - start;
    if argc > 1 { del = to_int_sat(*(args + 1)); }
    if del < 0 { del = 0; }
    if del > len - start { del = len - start; }
    i32 rm = gc_root_mark(&vm.heap);
    JsObject* r = js_new_array(&vm.heap, vm.array_proto);
    gc_root(&vm.heap, value_cell(&r.head));
    for i32 i = 0; i < start; i++ { js_array_set(r, r.elen, js_array_get(a, i)); }
    for i32 i = 2; i < argc; i++ { js_array_set(r, r.elen, *(args + i)); }
    for i32 i = start + del; i < len; i++ { js_array_set(r, r.elen, js_array_get(a, i)); }
    gc_root_reset(&vm.heap, rm);
    return value_cell(&r.head);
}

// Object.groupBy / Map.groupBy: the callback names a group per element.
private Value group_by(VM* vm, Value* args, i32 argc, bool as_map) {
    Value src = arg_at(args, argc, 0);
    Value fun = arg_at(args, argc, 1);
    if !value_is_callable(fun) {
        vm_throw_error(vm, ERR_TYPE, "callback is not a function");
        return value_undefined();
    }
    i32 rm = gc_root_mark(&vm.heap);
    JsObject* outo = null;
    JsMap* outm = null;
    Value outv;
    if as_map {
        outm = js_new_map(&vm.heap, vm_map_proto(vm), false);
        outv = value_cell(&outm.head);
    } else {
        outo = js_new_object(&vm.heap, null);   // null prototype, as specified
        outv = value_cell(&outo.head);
    }
    gc_root(&vm.heap, outv);
    Value it;
    if !vm_get_iterator(vm, src, &it) {
        gc_root_reset(&vm.heap, rm);
        return value_undefined();
    }
    gc_root(&vm.heap, it);
    i32 idx = 0;
    while true {
        Value e;
        bool done;
        if !vm_iter_next(vm, it, &e, &done) { break; }
        if done { break; }
        gc_root(&vm.heap, e);
        Value[2] ca = { e, value_int(idx) };
        Value k = vm_call_value(vm, fun, value_undefined(), &ca[0], 2);
        if vm.has_pending { break; }
        gc_root(&vm.heap, k);
        if as_map {
            i32 at = map_find(outm, k);
            if at < 0 {
                JsObject* bucket = js_new_array(&vm.heap, vm.array_proto);
                js_array_set(bucket, 0, e);
                map_put(outm, k, value_cell(&bucket.head));
            } else {
                Value bv = *(outm.vals + at);
                js_array_set(value_as_object(bv), value_as_object(bv).elen, e);
            }
        } else {
            str sk;
            u32 key = reflect_key(vm, k, &sk);
            Value bv;
            if js_get_prop(outo, key, &bv) && value_is_array(bv) {
                js_array_set(value_as_object(bv), value_as_object(bv).elen, e);
            } else {
                JsObject* bucket = js_new_array(&vm.heap, vm.array_proto);
                js_array_set(bucket, 0, e);
                js_set_prop(outo, key, value_cell(&bucket.head));
            }
        }
        idx++;
    }
    gc_root_reset(&vm.heap, rm);
    if vm.has_pending { return value_undefined(); }
    return outv;
}

private Value nat_object_groupby(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return group_by(as_vm(vmp), args, argc, false);
}

private Value nat_map_groupby(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return group_by(as_vm(vmp), args, argc, true);
}

private Value nat_arr_tosorted(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* a = this_arraylike(vm, thisv);
    if a == null { return value_undefined(); }
    // a materialized array-like is reachable from nothing else
    i32 arm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, value_cell(&a.head));
    defer gc_root_reset(&vm.heap, arm);
    i32 rm = gc_root_mark(&vm.heap);
    JsObject* r = arr_dense_copy(vm, a);
    Value rv = value_cell(&r.head);
    gc_root(&vm.heap, rv);
    Value sorted = nat_arr_sort(vmp, callee, rv, args, argc);
    gc_root_reset(&vm.heap, rm);
    return sorted;
}

// --- String -------------------------------------------------------------------

// Internal slot for a primitive-wrapper object's boxed value
// ([[NumberData]] / [[BooleanData]] / [[StringData]]). The '%' prefix
// keeps it out of enumeration and reflection.
private void set_wrapped_prim(VM* vm, JsObject* o, Value p) {
    props_set_desc(&o.props, bi_atom(vm, "%prim"), p, 0);
}

// If v is a wrapper object carrying a boxed primitive, returns it via out.
private bool wrapped_prim(VM* vm, Value v, Value* out) {
    if !value_is_object(v) { return false; }
    Value* p = props_get(&value_as_object(v).props, bi_atom(vm, "%prim"));
    if p == null { return false; }
    *out = *p;
    return true;
}

// Numeric this for Number.prototype methods: the number itself, or a
// Number wrapper's boxed value. NaN for anything else (loose callers).
// thisNumberValue: a number, or a Number wrapper's own primitive. Anything else
// is a TypeError -- these methods do not coerce their receiver, so
// Number.prototype.toFixed.call('2.345', 2) throws rather than formatting the
// string. The caller's result is discarded once the throw is pending.
private f64 num_this(VM* vm, Value thisv) {
    if value_is_number(thisv) { return js_to_number(thisv); }
    Value p;
    if wrapped_prim(vm, thisv, &p) && value_is_number(p) { return js_to_number(p); }
    vm_throw_error(vm, ERR_TYPE, "Number.prototype method called on an incompatible receiver");
    return 0.0 / 0.0;
}

// A String wrapper holds its primitive, its length, and its code units as own
// enumerable index properties, so it indexes, spreads and enumerates like the
// string it holds. Both `new String(s)` and ToObject(s) build one.
private void box_string_into(VM* vm, JsObject* o, Value p) {
    set_wrapped_prim(vm, o, p);
    props_set_desc(&o.props, bi_atom(vm, "length"), value_int(value_as_string(p).u16len), 0);
    str sv = sview(p);
    i32 off = 0;
    i32 idx = 0;
    while off < sv.len {
        i32 n;
        ignore utf8_decode(sv, off, &n);
        str one;
        one.data = sv.data + off;
        one.len = n;
        props_set_desc(&o.props, index_atom(vm, idx), new_str(vm, one), PROP_ENUMERABLE);
        off += n;
        idx++;
    }
}

private Value nat_string_ctor(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value p;
    if argc == 0 {
        p = new_str(vm, "");
    } else if value_is_symbol(*(args)) {
        // String(sym) is the descriptive string; new String(sym) throws.
        if value_is_object(thisv) {
            vm_throw_error(vm, ERR_TYPE, "Cannot convert a Symbol value to a string");
            return value_undefined();
        }
        return vm_symbol_desc(vm, *(args));
    } else {
        p = js_to_string_value(vm, *(args));
    }
    if vm.has_pending { return value_undefined(); }
    // new String(x): box the primitive on the fresh instance.
    if value_is_object(thisv) {
        box_string_into(vm, value_as_object(thisv), p);
        return thisv;
    }
    return p;
}

// Each argument is a UTF-16 code unit (ToUint16). Adjacent high+low
// surrogates combine into an astral code point; a lone surrogate is
// kept as WTF-8.
private Value nat_string_fromcharcode(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    str_buf sb;
    str_buf_init(&sb);
    i32 i = 0;
    while i < argc {
        f64 d = js_to_number(*(args + i));
        i32 unit = d == d ? (cast(i32, cast(i64, d)) & 0xFFFF) : 0;
        if unit >= 0xD800 && unit <= 0xDBFF && i + 1 < argc {
            f64 d2 = js_to_number(*(args + i + 1));
            i32 low = d2 == d2 ? (cast(i32, cast(i64, d2)) & 0xFFFF) : 0;
            if low >= 0xDC00 && low <= 0xDFFF {
                wtf8_put_cp(&sb, 0x10000 + ((unit - 0xD800) << 10) + (low - 0xDC00));
                i += 2;
                continue;
            }
        }
        wtf8_put_cp(&sb, unit);
        i++;
    }
    Value r = new_str(vm, str_buf_to_str(&sb));
    str_buf_free(&sb);
    return r;
}

// String.raw(strings, ...subs): joins strings.raw[i] with subs between.
private Value nat_string_raw(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value strings = arg_at(args, argc, 0);
    i32 rm = gc_root_mark(&vm.heap);
    Value raw;
    if !value_is_object(strings)
        || !vm_get_prop_value(vm, strings, bi_atom(vm, "raw"), &raw)
        || !value_is_array(raw) {
        gc_root_reset(&vm.heap, rm);
        return new_str(vm, "");
    }
    gc_root(&vm.heap, raw);
    JsObject* ra = value_as_object(raw);
    str_buf sb;
    str_buf_init(&sb);
    for i32 i = 0; i < ra.elen; i++ {
        Value seg = js_to_string_value(vm, js_array_get(ra, i));
        gc_root(&vm.heap, seg);
        str_buf_add(&sb, sview(seg));
        if i + 1 < ra.elen && i + 1 < argc {
            Value s = js_to_string_value(vm, *(args + i + 1));
            gc_root(&vm.heap, s);
            str_buf_add(&sb, sview(s));
        }
    }
    Value r = new_str(vm, str_buf_to_str(&sb));
    str_buf_free(&sb);
    gc_root_reset(&vm.heap, rm);
    return r;
}

// Each argument is a Unicode code point (0..0x10FFFF).
private Value nat_string_fromcodepoint(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    str_buf sb;
    str_buf_init(&sb);
    for i32 i = 0; i < argc; i++ {
        f64 d = js_to_number(*(args + i));
        i32 cp = cast(i32, cast(i64, d));
        if d != d || cast(f64, cp) != d || cp < 0 || cp > 0x10FFFF {
            str_buf_free(&sb);
            vm_throw_error(vm, ERR_RANGE, "Invalid code point");
            return value_undefined();
        }
        wtf8_put_cp(&sb, cp);
    }
    Value r = new_str(vm, str_buf_to_str(&sb));
    str_buf_free(&sb);
    return r;
}

// The UTF-16 unit at `idx` of a string cell, or -1 when out of range.
// ASCII strings (u16len == byte len) index directly; the rest resume
// from the cell's cursor.
private i32 gs_unit_at(GcString* g, i32 idx) {
    if idx < 0 || idx >= g.u16len { return -1; }
    str s = gc_string_view(g);
    if g.u16len == g.len { return cast(i32, *(s.data + idx)); }
    return u16_unit_at_cur(s, idx, &g.cur_u, &g.cur_off);
}

// Builds the UTF-16 unit range [start, end) of a string value as a new
// string. ASCII strings (u16len == byte len) index directly.
private Value str_u16_range(VM* vm, Value sv, i32 start, i32 end) {
    GcString* g = value_as_string(sv);
    str s = gc_string_view(g);
    if start < 0 { start = 0; }
    if end > g.u16len { end = g.u16len; }
    if end < start { end = start; }
    if g.u16len == g.len {
        if end - start == 1 { return vm_ascii_char(vm, *(s.data + start)); }
        str sub;
        sub.data = s.data + start;
        sub.len = end - start;
        return new_str(vm, sub);
    }
    str_buf sb;
    str_buf_init(&sb);
    u16_slice_into_cur(&sb, s, start, end, &g.cur_u, &g.cur_off);
    Value r = new_str(vm, str_buf_to_str(&sb));
    str_buf_free(&sb);
    return r;
}

private Value nat_str_charat(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 rm = gc_root_mark(&vm.heap);
    Value sv2 = js_to_string_value(vm, thisv);
    gc_root(&vm.heap, sv2);
    i32 i = to_int_arg(arg_at(args, argc, 0));
    i32 ulen = value_as_string(sv2).u16len;
    Value r;
    if i >= 0 && i < ulen {
        r = str_u16_range(vm, sv2, i, i + 1);
    } else {
        r = new_str(vm, "");
    }
    gc_root_reset(&vm.heap, rm);
    return r;
}

private Value nat_str_charcodeat(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 rm = gc_root_mark(&vm.heap);
    Value sv2 = js_to_string_value(vm, thisv);
    gc_root(&vm.heap, sv2);
    i32 i = to_int_arg(arg_at(args, argc, 0));
    i32 unit = gs_unit_at(value_as_string(sv2), i);
    gc_root_reset(&vm.heap, rm);
    if unit >= 0 { return value_int(unit); }
    return value_number(0.0 / 0.0);
}

private Value nat_str_codepointat(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 rm = gc_root_mark(&vm.heap);
    Value sv2 = js_to_string_value(vm, thisv);
    gc_root(&vm.heap, sv2);
    GcString* g = value_as_string(sv2);
    i32 i = to_int_arg(arg_at(args, argc, 0));
    i32 hi = gs_unit_at(g, i);
    gc_root_reset(&vm.heap, rm);
    if hi < 0 { return value_undefined(); }
    // a leading high surrogate followed by a low surrogate combines
    if hi >= 0xD800 && hi <= 0xDBFF {
        i32 lo = gs_unit_at(g, i + 1);
        if lo >= 0xDC00 && lo <= 0xDFFF {
            return value_int(0x10000 + ((hi - 0xD800) << 10) + (lo - 0xDC00));
        }
    }
    return value_int(hi);
}

private i32 str_find_from(str hay, str needle, i32 start_at) {
    if start_at < 0 { start_at = 0; }
    if needle.len == 0 { return start_at <= hay.len ? start_at : hay.len; }
    for i32 i = start_at; i + needle.len <= hay.len; i++ {
        str win;
        win.data = hay.data + i;
        win.len = needle.len;
        if str_equal(win, needle) { return i; }
    }
    return -1;
}

// Shared this/arg string extraction; both stay rooted until reset.
private Value nat_str_indexof(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 rm = gc_root_mark(&vm.heap);
    Value sv2 = js_to_string_value(vm, thisv);
    gc_root(&vm.heap, sv2);
    Value nv = js_to_string_value(vm, arg_at(args, argc, 0));
    gc_root(&vm.heap, nv);
    GcString* hg = value_as_string(sv2);
    str hay = gc_string_view(hg);
    bool ascii = hg.u16len == hg.len;
    i32 start_u = argc > 1 ? to_int_arg(*(args + 1)) : 0;
    i32 start_b = ascii ? start_u : u16_offset(hay, start_u);
    i32 f = str_find_from(hay, sview(nv), start_b);
    i32 r = f < 0 ? -1 : (ascii ? f : u16_byte_to_unit(hay, f));
    gc_root_reset(&vm.heap, rm);
    return value_int(r);
}

private Value nat_str_lastindexof(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 rm = gc_root_mark(&vm.heap);
    Value sv2 = js_to_string_value(vm, thisv);
    gc_root(&vm.heap, sv2);
    Value nv = js_to_string_value(vm, arg_at(args, argc, 0));
    gc_root(&vm.heap, nv);
    GcString* hg = value_as_string(sv2);
    str hay = gc_string_view(hg);
    str needle = sview(nv);
    bool ascii = hg.u16len == hg.len;
    // the optional second argument caps where a match may start; NaN, which an
    // unparsable value gives, means no cap
    i32 limit = 2147483647;
    Value pv = arg_at(args, argc, 1);
    if !value_is_undefined(pv) {
        f64 pf = js_to_number(pv);
        if pf == pf {
            if pf < 0.0 { limit = 0; }
            else if pf < 2147483647.0 { limit = cast(i32, pf); }
        }
    }
    i32 best = -1;
    i32 i = 0;
    while true {
        i32 f = str_find_from(hay, needle, i);
        if f < 0 { break; }
        if (ascii ? f : u16_byte_to_unit(hay, f)) > limit { break; }
        best = f;
        i = f + 1;
    }
    i32 r = best < 0 ? -1 : (ascii ? best : u16_byte_to_unit(hay, best));
    gc_root_reset(&vm.heap, rm);
    return value_int(r);
}

private Value nat_str_includes(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 rm = gc_root_mark(&vm.heap);
    Value sv2 = js_to_string_value(vm, thisv);
    gc_root(&vm.heap, sv2);
    Value nv = js_to_string_value(vm, arg_at(args, argc, 0));
    gc_root(&vm.heap, nv);
    // the optional second argument is where the search starts
    i32 begin = 0;
    if !value_is_undefined(arg_at(args, argc, 1)) { begin = to_int_sat(arg_at(args, argc, 1)); }
    if begin < 0 { begin = 0; }
    str hay = sview(sv2);
    bool r = false;
    if begin <= hay.len { r = str_find_from(hay, sview(nv), begin) >= 0; }
    gc_root_reset(&vm.heap, rm);
    return value_bool(r);
}

private Value nat_str_startswith(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 rm = gc_root_mark(&vm.heap);
    Value sv2 = js_to_string_value(vm, thisv);
    gc_root(&vm.heap, sv2);
    Value nv = js_to_string_value(vm, arg_at(args, argc, 0));
    gc_root(&vm.heap, nv);
    // the optional second argument is the position to match at
    i32 begin = 0;
    if !value_is_undefined(arg_at(args, argc, 1)) { begin = to_int_sat(arg_at(args, argc, 1)); }
    if begin < 0 { begin = 0; }
    str hay = sview(sv2);
    bool r = false;
    if begin <= hay.len {
        str tail;
        tail.data = hay.data + begin;
        tail.len = hay.len - begin;
        r = str_starts_with(tail, sview(nv));
    }
    gc_root_reset(&vm.heap, rm);
    return value_bool(r);
}

private Value nat_str_endswith(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 rm = gc_root_mark(&vm.heap);
    Value sv2 = js_to_string_value(vm, thisv);
    gc_root(&vm.heap, sv2);
    Value nv = js_to_string_value(vm, arg_at(args, argc, 0));
    gc_root(&vm.heap, nv);
    // the optional second argument is the end of the region to test
    str hay = sview(sv2);
    i32 end = hay.len;
    if !value_is_undefined(arg_at(args, argc, 1)) { end = to_int_sat(arg_at(args, argc, 1)); }
    if end < 0 { end = 0; }
    if end > hay.len { end = hay.len; }
    str head;
    head.data = hay.data;
    head.len = end;
    bool r = str_ends_with(head, sview(nv));
    gc_root_reset(&vm.heap, rm);
    return value_bool(r);
}

private Value nat_str_slice(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 rm = gc_root_mark(&vm.heap);
    Value sv2 = js_to_string_value(vm, thisv);
    gc_root(&vm.heap, sv2);
    i32 ulen = value_as_string(sv2).u16len;
    i32 start = rel_index(argc > 0 ? to_int_sat(*(args)) : 0, ulen);
    i32 end = ulen;
    if argc > 1 && !value_is_undefined(*(args + 1)) {
        end = rel_index(to_int_sat(*(args + 1)), ulen);
    }
    if end < start { end = start; }
    Value r = str_u16_range(vm, sv2, start, end);
    gc_root_reset(&vm.heap, rm);
    return r;
}

private Value nat_str_substring(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 rm = gc_root_mark(&vm.heap);
    Value sv2 = js_to_string_value(vm, thisv);
    gc_root(&vm.heap, sv2);
    i32 ulen = value_as_string(sv2).u16len;
    i32 a = argc > 0 ? to_int_sat(*(args)) : 0;
    i32 b = ulen;
    if argc > 1 && !value_is_undefined(*(args + 1)) {
        b = to_int_sat(*(args + 1));
    }
    if a < 0 { a = 0; }
    if b < 0 { b = 0; }
    if a > ulen { a = ulen; }
    if b > ulen { b = ulen; }
    if a > b {
        i32 t = a;
        a = b;
        b = t;
    }
    Value r = str_u16_range(vm, sv2, a, b);
    gc_root_reset(&vm.heap, rm);
    return r;
}

// Case-maps one code point: ASCII plus the Latin-1 letters. Beyond
// Latin-1 (Greek, Cyrillic, ...) is left unmapped — a documented gap.
// Simple one-to-one case mapping over the scripts whose alphabets are plain
// offset ranges: ASCII, Latin-1, Greek and Cyrillic. Anything outside them is
// returned unchanged, since the full mapping needs Unicode tables.
private i32 case_map_cp(i32 cp, bool upper) {
    if upper {
        if cp >= 'a' && cp <= 'z' { return cp - 32; }
        if cp >= 0xE0 && cp <= 0xFE && cp != 0xF7 { return cp - 0x20; }
        if cp == 0xFF { return 0x178; }
        if cp == 0xB5 { return 0x39C; }              // micro sign -> Greek Mu
        if cp >= 0x3B1 && cp <= 0x3C1 { return cp - 0x20; }   // Greek alpha..rho
        if cp == 0x3C2 { return 0x3A3; }             // final sigma -> Sigma
        if cp >= 0x3C3 && cp <= 0x3CB { return cp - 0x20; }   // sigma..upsilon-dia
        // the accented (tonos) vowels sit apart from their capitals
        if cp == 0x3AC { return 0x386; }
        if cp >= 0x3AD && cp <= 0x3AF { return cp + 0x25; }
        if cp == 0x3CC { return 0x38C; }
        if cp >= 0x3CD && cp <= 0x3CE { return cp - 0x3F; }
        if cp >= 0x430 && cp <= 0x44F { return cp - 0x20; }   // Cyrillic a..ya
        if cp >= 0x450 && cp <= 0x45F { return cp - 0x50; }   // Cyrillic ie..dzhe
        return cp;
    }
    if cp >= 'A' && cp <= 'Z' { return cp + 32; }
    if cp >= 0xC0 && cp <= 0xDE && cp != 0xD7 { return cp + 0x20; }
    if cp == 0x178 { return 0xFF; }
    if cp >= 0x391 && cp <= 0x3A1 { return cp + 0x20; }       // Greek Alpha..Rho
    if cp >= 0x3A3 && cp <= 0x3AB { return cp + 0x20; }       // Sigma..Upsilon-dia
    if cp == 0x386 { return 0x3AC; }
    if cp >= 0x388 && cp <= 0x38A { return cp - 0x25; }
    if cp == 0x38C { return 0x3CC; }
    if cp >= 0x38E && cp <= 0x38F { return cp + 0x3F; }
    if cp >= 0x410 && cp <= 0x42F { return cp + 0x20; }       // Cyrillic A..Ya
    if cp >= 0x400 && cp <= 0x40F { return cp + 0x50; }       // Cyrillic IE..DZHE
    return cp;
}

// Whether the code point at `off` continues a word, which decides whether a
// capital Sigma lowercases to its final form.
private bool greek_letter_follows(str s, i32 off) {
    if off >= s.len { return false; }
    i32 n;
    i32 cp = utf8_decode(s, off, &n);
    if cp >= 'a' && cp <= 'z' { return true; }
    if cp >= 'A' && cp <= 'Z' { return true; }
    return cp >= 0x386 && cp <= 0x3CE;
}

private Value str_case_map(VM* vm, Value thisv, bool upper) {
    i32 rm = gc_root_mark(&vm.heap);
    Value sv2 = js_to_string_value(vm, thisv);
    gc_root(&vm.heap, sv2);
    str s = sview(sv2);
    // a string already in the case asked for is its own answer: a style
    // key or a tag name is lowercased on every write
    i32 off = 0;
    bool same = true;
    while same && off < s.len {
        i32 n;
        i32 cp = utf8_decode(s, off, &n);
        off += n;
        if (upper && cp == 0xDF) || (!upper && cp == 0x3A3) || case_map_cp(cp, upper) != cp { same = false; }
    }
    if same { gc_root_reset(&vm.heap, rm); return sv2; }
    str_buf sb;
    str_buf_init(&sb);
    off = 0;
    while off < s.len {
        i32 n;
        i32 cp = utf8_decode(s, off, &n);
        off += n;
        if upper && cp == 0xDF {          // ß -> SS
            wtf8_put_cp(&sb, 'S');
            wtf8_put_cp(&sb, 'S');
        } else if !upper && cp == 0x3A3 && !greek_letter_follows(s, off) {
            wtf8_put_cp(&sb, 0x3C2);      // word-final Sigma -> final sigma
        } else {
            wtf8_put_cp(&sb, case_map_cp(cp, upper));
        }
    }
    Value r = new_str(vm, str_buf_to_str(&sb));
    str_buf_free(&sb);
    gc_root_reset(&vm.heap, rm);
    return r;
}

private Value nat_str_toupper(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return str_case_map(as_vm(vmp), thisv, true);
}

private Value nat_str_tolower(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return str_case_map(as_vm(vmp), thisv, false);
}

// Legacy substr(start, length) with a negative-start offset from the end.
private Value nat_str_substr(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 rm = gc_root_mark(&vm.heap);
    Value sv2 = js_to_string_value(vm, thisv);
    gc_root(&vm.heap, sv2);
    i32 ulen = value_as_string(sv2).u16len;
    i32 start = argc > 0 ? to_int_sat(*(args)) : 0;
    if start < 0 {
        start = ulen + start;
        if start < 0 { start = 0; }
    }
    if start > ulen { start = ulen; }
    i32 len = ulen - start;
    if argc > 1 && !value_is_undefined(*(args + 1)) {
        len = to_int_sat(*(args + 1));
        if len < 0 { len = 0; }
    }
    // compare against the remaining count, not start+len, to avoid overflow
    if len > ulen - start { len = ulen - start; }
    Value r = str_u16_range(vm, sv2, start, start + len);
    gc_root_reset(&vm.heap, rm);
    return r;
}

private Value nat_str_localecompare(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 rm = gc_root_mark(&vm.heap);
    Value av = js_to_string_value(vm, thisv);
    gc_root(&vm.heap, av);
    Value bv = js_to_string_value(vm, arg_at(args, argc, 0));
    gc_root(&vm.heap, bv);
    i32 c = js_str_cmp(sview(av), sview(bv));
    gc_root_reset(&vm.heap, rm);
    return value_int(c < 0 ? -1 : (c > 0 ? 1 : 0));
}

// Unicode normalization is a no-op: already-composed input (the common
// case) round-trips unchanged.
// Not a real normalisation: the mapping tables are not carried. The form
// argument is still validated, so a bad one is the RangeError it should be
// rather than a silent pass-through.
private Value nat_str_normalize(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value fv = arg_at(args, argc, 0);
    if !value_is_undefined(fv) {
        Value fs = js_to_string_value(vm, fv);
        if vm.has_pending { return value_undefined(); }
        str f = sview(fs);
        if !str_equal(f, "NFC") && !str_equal(f, "NFD")
            && !str_equal(f, "NFKC") && !str_equal(f, "NFKD") {
            vm_throw_error(vm, ERR_RANGE, "form must be NFC, NFD, NFKC or NFKD");
            return value_undefined();
        }
    }
    return js_to_string_value(vm, thisv);
}

private bool is_ws_byte(u8 c) {
    return c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == 11 || c == 12;
}

// Narrows [a, b) past the whitespace the spec recognises, which is more than
// the ASCII blanks: NBSP, the BOM, the line separators and the Zs category.
private void trim_bounds(str s, i32* pa, i32* pb, bool left, bool right) {
    i32 a = *pa;
    i32 b = *pb;
    if left {
        while a < b {
            i32 w = js_ws_len(s, a);
            if w == 0 || a + w > b { break; }
            a += w;
        }
    }
    if right {
        while b > a {
            i32 w = 0;
            if js_ws_len(s, b - 1) == 1 { w = 1; }
            else if b - 2 >= a && js_ws_len(s, b - 2) == 2 { w = 2; }
            else if b - 3 >= a && js_ws_len(s, b - 3) == 3 { w = 3; }
            if w == 0 { break; }
            b -= w;
        }
    }
    *pa = a;
    *pb = b;
}

// Well-formedness is the absence of an unpaired surrogate, which the WTF-8
// helpers already detect and repair.
private Value nat_str_iswellformed(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 rm = gc_root_mark(&vm.heap);
    Value sv2 = js_to_string_value(vm, thisv);
    gc_root(&vm.heap, sv2);
    bool ok = !wtf8_has_surrogate(sview(sv2));
    gc_root_reset(&vm.heap, rm);
    return value_bool(ok);
}

// Each unpaired surrogate becomes U+FFFD.
private Value nat_str_towellformed(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 rm = gc_root_mark(&vm.heap);
    Value sv2 = js_to_string_value(vm, thisv);
    gc_root(&vm.heap, sv2);
    str_buf sb;
    str_buf_init(&sb);
    wtf8_sanitize_into(&sb, sview(sv2));
    Value r = new_str(vm, str_buf_to_str(&sb));
    str_buf_free(&sb);
    gc_root_reset(&vm.heap, rm);
    return r;
}

private Value nat_str_trim(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 rm = gc_root_mark(&vm.heap);
    Value sv2 = js_to_string_value(vm, thisv);
    gc_root(&vm.heap, sv2);
    str s = sview(sv2);
    i32 a = 0;
    i32 b = s.len;
    trim_bounds(s, &a, &b, true, true);
    if a == 0 && b == s.len { gc_root_reset(&vm.heap, rm); return sv2; }
    str sub;
    sub.data = s.data + a;
    sub.len = b - a;
    Value r = new_str(vm, sub);
    gc_root_reset(&vm.heap, rm);
    return r;
}

private Value nat_str_split(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 rm = gc_root_mark(&vm.heap);
    Value sv2 = js_to_string_value(vm, thisv);
    gc_root(&vm.heap, sv2);
    str s = sview(sv2);
    JsObject* arr = js_new_array(&vm.heap, vm.array_proto);
    gc_root(&vm.heap, value_cell(&arr.head));
    Value sepv = arg_at(args, argc, 0);
    if value_is_undefined(sepv) {
        js_array_set(arr, 0, sv2);
        gc_root_reset(&vm.heap, rm);
        return value_cell(&arr.head);
    }
    Value sepsv = js_to_string_value(vm, sepv);
    gc_root(&vm.heap, sepsv);
    str sep = sview(sepsv);
    i32 limit = -1;
    if argc > 1 && !value_is_undefined(*(args + 1)) {
        limit = to_int_arg(*(args + 1));
        if limit < 0 { limit = 0; }
    }
    i32 n = 0;
    if sep.len == 0 {
        // split into UTF-16 code units
        i32 ulen = value_as_string(sv2).u16len;
        for i32 i = 0; i < ulen; i++ {
            if limit >= 0 && n >= limit { break; }
            js_array_set(arr, n, str_u16_range(vm, sv2, i, i + 1));
            n++;
        }
    } else {
        i32 at = 0;
        bool capped = false;
        while true {
            if limit >= 0 && n >= limit { capped = true; break; }
            i32 f = str_find_from(s, sep, at);
            if f < 0 { break; }
            str part;
            part.data = s.data + at;
            part.len = f - at;
            js_array_set(arr, n, new_str(vm, part));
            n++;
            at = f + sep.len;
        }
        if !capped && (limit < 0 || n < limit) {
            str tail;
            tail.data = s.data + at;
            tail.len = s.len - at;
            js_array_set(arr, n, new_str(vm, tail));
        }
    }
    gc_root_reset(&vm.heap, rm);
    return value_cell(&arr.head);
}

private Value nat_str_repeat(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 n = to_int_arg(arg_at(args, argc, 0));
    if n < 0 {
        vm_throw_error(vm, ERR_RANGE, "invalid repeat count");
        return value_undefined();
    }
    i32 rm = gc_root_mark(&vm.heap);
    Value sv2 = js_to_string_value(vm, thisv);
    gc_root(&vm.heap, sv2);
    str s = sview(sv2);
    str_buf sb;
    str_buf_init(&sb);
    for i32 i = 0; i < n; i++ {
        str_buf_add(&sb, s);
    }
    Value r = new_str(vm, str_buf_to_str(&sb));
    str_buf_free(&sb);
    gc_root_reset(&vm.heap, rm);
    return r;
}

private Value str_pad(VM* vm, Value thisv, Value* args, i32 argc, bool at_start) {
    i32 rm = gc_root_mark(&vm.heap);
    Value sv2 = js_to_string_value(vm, thisv);
    gc_root(&vm.heap, sv2);
    str s = sview(sv2);
    i32 src_u = value_as_string(sv2).u16len;
    i32 target = to_int_arg(arg_at(args, argc, 0));
    str pad = " ";
    if argc > 1 && !value_is_undefined(*(args + 1)) {
        Value pv = js_to_string_value(vm, *(args + 1));
        gc_root(&vm.heap, pv);
        pad = sview(pv);
    }
    if target <= src_u || pad.len == 0 {
        gc_root_reset(&vm.heap, rm);
        return sv2;
    }
    i32 pad_u = u16_count(pad);
    str_buf sb;
    str_buf_init(&sb);
    if !at_start { str_buf_add(&sb, s); }
    i32 need = target - src_u;   // code units to add
    while need > 0 {
        if need >= pad_u {
            str_buf_add(&sb, pad);
            need -= pad_u;
        } else {
            u16_slice_into(&sb, pad, 0, need);
            need = 0;
        }
    }
    if at_start { str_buf_add(&sb, s); }
    Value r = new_str(vm, str_buf_to_str(&sb));
    str_buf_free(&sb);
    gc_root_reset(&vm.heap, rm);
    return r;
}

private Value nat_str_padstart(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return str_pad(as_vm(vmp), thisv, args, argc, true);
}

private Value nat_str_padend(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return str_pad(as_vm(vmp), thisv, args, argc, false);
}

private Value str_replace_impl(VM* vm, Value thisv, Value* args, i32 argc, bool all) {
    i32 rm = gc_root_mark(&vm.heap);
    Value sv2 = js_to_string_value(vm, thisv);
    gc_root(&vm.heap, sv2);
    Value pv = js_to_string_value(vm, arg_at(args, argc, 0));
    gc_root(&vm.heap, pv);
    Value rv = arg_at(args, argc, 1);
    bool fn_repl = value_is_callable(rv);
    Value rsv = value_undefined();
    if !fn_repl {
        rsv = js_to_string_value(vm, rv);
        gc_root(&vm.heap, rsv);
    }
    str s = sview(sv2);
    str pat = sview(pv);
    str_buf sb;
    str_buf_init(&sb);
    i32 at = 0;
    while at <= s.len {
        i32 f = str_find_from(s, pat, at);
        if f < 0 || (pat.len == 0 && at > 0) { break; }
        str pre;
        pre.data = s.data + at;
        pre.len = f - at;
        str_buf_add(&sb, pre);
        if fn_repl {
            Value[1] cargs = { pv };
            Value fr = vm_call_value(vm, rv, value_undefined(), &cargs[0], 1);
            if vm.has_pending {
                str_buf_free(&sb);
                gc_root_reset(&vm.heap, rm);
                return value_undefined();
            }
            gc_root(&vm.heap, fr);
            Value frs = js_to_string_value(vm, fr);
            gc_root(&vm.heap, frs);
            str_buf_add(&sb, sview(frs));
        } else {
            str_buf_add(&sb, sview(rsv));
        }
        at = f + pat.len;
        if pat.len == 0 { break; }
        if !all { break; }
    }
    str tail;
    tail.data = s.data + at;
    tail.len = s.len - at;
    str_buf_add(&sb, tail);
    Value r = new_str(vm, str_buf_to_str(&sb));
    str_buf_free(&sb);
    gc_root_reset(&vm.heap, rm);
    return r;
}

private Value nat_str_replace(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return str_replace_impl(as_vm(vmp), thisv, args, argc, false);
}

private Value nat_str_replaceall(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return str_replace_impl(as_vm(vmp), thisv, args, argc, true);
}

private Value nat_str_tostring(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    if value_is_string(thisv) { return thisv; }
    Value p;
    if wrapped_prim(vm, thisv, &p) && value_is_string(p) { return p; }
    vm_throw_error(vm, ERR_TYPE, "String.prototype.toString requires that 'this' be a String");
    return value_undefined();
}

private Value nat_str_concat(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 rm = gc_root_mark(&vm.heap);
    Value sv2 = js_to_string_value(vm, thisv);
    gc_root(&vm.heap, sv2);
    str_buf sb;
    str_buf_init(&sb);
    str_buf_add(&sb, sview(sv2));
    for i32 i = 0; i < argc; i++ {
        Value a = js_to_string_value(vm, *(args + i));
        gc_root(&vm.heap, a);
        str_buf_add(&sb, sview(a));
    }
    Value r = new_str(vm, str_buf_to_str(&sb));
    str_buf_free(&sb);
    gc_root_reset(&vm.heap, rm);
    return r;
}

private Value nat_str_at(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 rm = gc_root_mark(&vm.heap);
    Value sv2 = js_to_string_value(vm, thisv);
    gc_root(&vm.heap, sv2);
    i32 ulen = value_as_string(sv2).u16len;
    i32 i = to_int_arg(arg_at(args, argc, 0));
    if i < 0 { i += ulen; }
    Value r;
    if i < 0 || i >= ulen {
        r = value_undefined();
    } else {
        r = str_u16_range(vm, sv2, i, i + 1);
    }
    gc_root_reset(&vm.heap, rm);
    return r;
}

private Value str_trim_side(VM* vm, Value thisv, bool left, bool right) {
    i32 rm = gc_root_mark(&vm.heap);
    Value sv2 = js_to_string_value(vm, thisv);
    gc_root(&vm.heap, sv2);
    str s = sview(sv2);
    i32 a = 0;
    i32 b = s.len;
    trim_bounds(s, &a, &b, left, right);
    if a == 0 && b == s.len { gc_root_reset(&vm.heap, rm); return sv2; }
    str sub;
    sub.data = s.data + a;
    sub.len = b - a;
    Value r = new_str(vm, sub);
    gc_root_reset(&vm.heap, rm);
    return r;
}

private Value nat_str_trimstart(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return str_trim_side(as_vm(vmp), thisv, true, false);
}
private Value nat_str_trimend(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return str_trim_side(as_vm(vmp), thisv, false, true);
}

private Value nat_object_fromentries(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* o = js_new_object(&vm.heap, vm.object_proto);
    i32 rm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, value_cell(&o.head));
    Value src = arg_at(args, argc, 0);
    if value_is_array(src) {
        JsObject* a = value_as_object(src);
        for i32 i = 0; i < a.elen; i++ {
            Value pair = js_array_get(a, i);
            if value_is_array(pair) {
                JsObject* p = value_as_object(pair);
                Value ks = js_to_string_value(vm, js_array_get(p, 0));
                vm_push(vm, ks);
                u32 atom = vm_atom_of_string(vm, value_as_string(ks));
                vm_pop(vm);
                js_set_prop(o, atom, js_array_get(p, 1));
            }
        }
    } else if value_is_object(src) || value_is_map(src) || value_is_generator(src) {
        // any iterable of [key, value] entries (e.g. a Map)
        Value it;
        if vm_get_iterator(vm, src, &it) {
            gc_root(&vm.heap, it);
            while true {
                Value e;
                bool done;
                if !vm_iter_next(vm, it, &e, &done) { break; }
                if done { break; }
                if value_is_array(e) {
                    JsObject* p = value_as_object(e);
                    Value ks = js_to_string_value(vm, js_array_get(p, 0));
                    vm_push(vm, ks);
                    u32 atom = vm_atom_of_string(vm, value_as_string(ks));
                    vm_pop(vm);
                    js_set_prop(o, atom, js_array_get(p, 1));
                }
            }
        }
    }
    gc_root_reset(&vm.heap, rm);
    return value_cell(&o.head);
}

private Value nat_object_is(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return value_bool(js_same_value(arg_at(args, argc, 0), arg_at(args, argc, 1)));
}

private Value nat_object_hasown(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    return value_bool(own_prop_exists(vm, arg_at(args, argc, 0), arg_at(args, argc, 1)));
}

// --- Number / Boolean ------------------------------------------------------------

private Value nat_number_ctor(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value p;
    if argc == 0 {
        p = value_int(0);
    } else {
        Value x = *(args);
        if value_is_bigint(x) { p = js_number_value(bn_to_f64(bigint_view(value_as_bigint(x)))); }
        else { p = js_number_value(vm_to_number(vm, x)); }
    }
    if vm.has_pending { return value_undefined(); }
    if value_is_object(thisv) { set_wrapped_prim(vm, value_as_object(thisv), p); return thisv; }
    return p;
}

private Value nat_boolean_ctor(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value p = value_bool(js_truthy(arg_at(args, argc, 0)));
    if value_is_object(thisv) { set_wrapped_prim(vm, value_as_object(thisv), p); return thisv; }
    return p;
}

private Value nat_bool_valueof(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    if value_is_bool(thisv) { return thisv; }
    Value p;
    if wrapped_prim(vm, thisv, &p) && value_is_bool(p) { return p; }
    vm_throw_error(vm, ERR_TYPE, "Boolean.prototype.valueOf requires that 'this' be a Boolean");
    return value_undefined();
}

private Value nat_bool_tostring(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value b = thisv;
    if !value_is_bool(thisv) {
        Value p;
        if wrapped_prim(vm, thisv, &p) && value_is_bool(p) { b = p; }
        else {
            vm_throw_error(vm, ERR_TYPE, "Boolean.prototype.toString requires that 'this' be a Boolean");
            return value_undefined();
        }
    }
    return new_str(vm, value_is_true(b) ? "true" : "false");
}

private Value nat_num_isinteger(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    Value v = arg_at(args, argc, 0);
    if !value_is_number(v) { return value_bool(false); }
    f64 d = js_to_number(v);
    return value_bool(d == d && cast(f64, cast(i64, d)) == d);
}

private Value nat_num_issafeinteger(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    Value v = arg_at(args, argc, 0);
    if !value_is_number(v) { return value_bool(false); }
    f64 d = js_to_number(v);
    if d != d { return value_bool(false); }
    if cast(f64, cast(i64, d)) != d { return value_bool(false); }
    return value_bool(d <= 9007199254740991.0 && d >= -9007199254740991.0);
}

private Value nat_num_isfinite(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    Value v = arg_at(args, argc, 0);
    if !value_is_number(v) { return value_bool(false); }
    f64 d = js_to_number(v);
    f64 inf = 1.0e308 * 10.0;
    return value_bool(d == d && d != inf && d != -inf);
}

private Value nat_num_isnan(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    Value v = arg_at(args, argc, 0);
    if !value_is_number(v) { return value_bool(false); }
    f64 d = js_to_number(v);
    return value_bool(d != d);
}

private Value nat_global_isnan(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    f64 d = js_to_number(arg_at(args, argc, 0));
    return value_bool(d != d);
}

private Value nat_global_isfinite(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    f64 d = js_to_number(arg_at(args, argc, 0));
    f64 inf = 1.0e308 * 10.0;
    return value_bool(d == d && d != inf && d != -inf);
}

private bool uri_unreserved(u8 c) {
    if c >= 'A' && c <= 'Z' { return true; }
    if c >= 'a' && c <= 'z' { return true; }
    if c >= '0' && c <= '9' { return true; }
    return c == '-' || c == '_' || c == '.' || c == '!' || c == '~'
        || c == '*' || c == '\'' || c == '(' || c == ')';
}

private bool uri_reserved(u8 c) {
    return c == ';' || c == ',' || c == '/' || c == '?' || c == ':'
        || c == '@' || c == '&' || c == '=' || c == '+' || c == '$' || c == '#';
}

// component=true is encodeURIComponent; false keeps reserved chars (encodeURI).
private Value uri_encode(VM* vm, Value thisv, Value* args, i32 argc, bool component) {
    i32 rm = gc_root_mark(&vm.heap);
    Value sv = js_to_string_value(vm, arg_at(args, argc, 0));
    gc_root(&vm.heap, sv);
    str s = sview(sv);
    str_buf sb;
    str_buf_init(&sb);
    str hex = "0123456789ABCDEF";
    for i32 i = 0; i < s.len; i++ {
        u8 c = *(s.data + i);
        // A surrogate that never found its pair has no UTF-8 form. tsmc keeps
        // it as ED A0..BF, which is exactly what the encoders must refuse.
        if c == 0xED && i + 1 < s.len && *(s.data + i + 1) >= 0xA0 {
            str_buf_free(&sb);
            gc_root_reset(&vm.heap, rm);
            vm_throw_error(vm, ERR_URI, "URI malformed");
            return value_undefined();
        }
        if uri_unreserved(c) || (!component && uri_reserved(c)) {
            str one;
            one.data = s.data + i;
            one.len = 1;
            str_buf_add(&sb, one);
        } else {
            u8[3] esc;
            esc[0] = '%';
            esc[1] = *(hex.data + (c >> 4));
            esc[2] = *(hex.data + (c & 15));
            str e;
            e.data = &esc[0];
            e.len = 3;
            str_buf_add(&sb, e);
        }
    }
    Value r = new_str(vm, str_buf_to_str(&sb));
    str_buf_free(&sb);
    gc_root_reset(&vm.heap, rm);
    return r;
}

private i32 hex_val(u8 c) {
    if c >= '0' && c <= '9' { return c - '0'; }
    if c >= 'A' && c <= 'F' { return c - 'A' + 10; }
    if c >= 'a' && c <= 'f' { return c - 'a' + 10; }
    return -1;
}

private Value uri_decode(VM* vm, Value thisv, Value* args, i32 argc, bool component) {
    i32 rm = gc_root_mark(&vm.heap);
    Value sv = js_to_string_value(vm, arg_at(args, argc, 0));
    gc_root(&vm.heap, sv);
    str s = sview(sv);
    str_buf sb;
    str_buf_init(&sb);
    i32 i = 0;
    while i < s.len {
        u8 c = *(s.data + i);
        i32 hi = -1;
        i32 lo = -1;
        if c == '%' && i + 2 < s.len {
            hi = hex_val(*(s.data + i + 1));
            lo = hex_val(*(s.data + i + 2));
        }
        if hi >= 0 && lo >= 0 {
            u8 b = cast(u8, (hi << 4) | lo);
            // decodeURI leaves reserved-char escapes intact
            if !component && uri_reserved(b) {
                str keep;
                keep.data = s.data + i;
                keep.len = 3;
                str_buf_add(&sb, keep);
            } else if b < 0x80 {
                u8[1] bb;
                bb[0] = b;
                str one;
                one.data = &bb[0];
                one.len = 1;
                str_buf_add(&sb, one);
            } else {
                // A byte above ASCII opens a sequence whose continuation
                // bytes must be escaped too, and must spell one code point:
                // no truncated tail, no overlong form, no surrogate, nothing
                // past U+10FFFF. Anything else is malformed input, not a
                // replacement character.
                i32 need = 0;
                i32 cp = 0;
                i32 lo_bound = 0;
                if b >= 0xC2 && b <= 0xDF { need = 1; cp = b & 0x1F; lo_bound = 0x80; }
                else if b >= 0xE0 && b <= 0xEF { need = 2; cp = b & 0x0F; lo_bound = 0x800; }
                else if b >= 0xF0 && b <= 0xF4 { need = 3; cp = b & 0x07; lo_bound = 0x10000; }
                else { need = -1; }
                i32 at = i + 3;
                for i32 k = 0; k < need; k++ {
                    if at + 2 >= s.len || *(s.data + at) != '%' { need = -1; break; }
                    i32 h2 = hex_val(*(s.data + at + 1));
                    i32 l2 = hex_val(*(s.data + at + 2));
                    if h2 < 0 || l2 < 0 { need = -1; break; }
                    i32 cb = (h2 << 4) | l2;
                    if cb < 0x80 || cb > 0xBF { need = -1; break; }
                    cp = (cp << 6) | (cb & 0x3F);
                    at += 3;
                }
                if need < 0 || cp < lo_bound || cp > 0x10FFFF
                    || (cp >= 0xD800 && cp <= 0xDFFF) {
                    str_buf_free(&sb);
                    gc_root_reset(&vm.heap, rm);
                    vm_throw_error(vm, ERR_URI, "URI malformed");
                    return value_undefined();
                }
                str seq;
                seq.data = s.data + i;
                seq.len = at - i;
                // re-emit the octets the escapes spelled
                for i32 k = 0; k < seq.len; k += 3 {
                    i32 hh = hex_val(*(seq.data + k + 1));
                    i32 ll = hex_val(*(seq.data + k + 2));
                    str_buf_add_byte(&sb, cast(u8, (hh << 4) | ll));
                }
                i = at;
                continue;
            }
            i += 3;
        } else if c == '%' {
            // a '%' not followed by two hex digits is malformed input
            str_buf_free(&sb);
            gc_root_reset(&vm.heap, rm);
            vm_throw_error(vm, ERR_URI, "URI malformed");
            return value_undefined();
        } else {
            str one;
            one.data = s.data + i;
            one.len = 1;
            str_buf_add(&sb, one);
            i++;
        }
    }
    Value r = new_str(vm, str_buf_to_str(&sb));
    str_buf_free(&sb);
    gc_root_reset(&vm.heap, rm);
    return r;
}

private Value nat_encode_uri_comp(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return uri_encode(as_vm(vmp), thisv, args, argc, true);
}
private Value nat_encode_uri(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return uri_encode(as_vm(vmp), thisv, args, argc, false);
}
private Value nat_decode_uri_comp(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return uri_decode(as_vm(vmp), thisv, args, argc, true);
}
private Value nat_decode_uri(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return uri_decode(as_vm(vmp), thisv, args, argc, false);
}

// The legacy `escape` / `unescape` globals. They operate on UTF-16 code
// units; this iterates code points, which agrees with Node across the BMP
// (astral scalars still emit a surrogate pair, per spec). Common today only
// via `unescape(encodeURIComponent(s))` for UTF-8 byte strings.
private bool escape_unmodified(u32 cp) {
    if (cp >= 'A' && cp <= 'Z') || (cp >= 'a' && cp <= 'z') || (cp >= '0' && cp <= '9') { return true; }
    return cp == '@' || cp == '*' || cp == '_' || cp == '+' || cp == '-' || cp == '.' || cp == '/';
}

private void escape_put_u(str_buf* sb, str hex, u32 v16) {
    u8[6] esc;
    esc[0] = '%';
    esc[1] = 'u';
    esc[2] = *(hex.data + ((v16 >> 12) & 15));
    esc[3] = *(hex.data + ((v16 >> 8) & 15));
    esc[4] = *(hex.data + ((v16 >> 4) & 15));
    esc[5] = *(hex.data + (v16 & 15));
    str e;
    e.data = &esc[0];
    e.len = 6;
    str_buf_add(sb, e);
}

private Value nat_escape(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 rm = gc_root_mark(&vm.heap);
    Value sv = js_to_string_value(vm, arg_at(args, argc, 0));
    gc_root(&vm.heap, sv);
    str s = sview(sv);
    str_buf sb;
    str_buf_init(&sb);
    str hex = "0123456789ABCDEF";
    i32 off = 0;
    while off < s.len {
        i32 n;
        u32 cp = cast(u32, utf8_decode(s, off, &n));
        off += n;
        if escape_unmodified(cp) {
            u8[1] ch;
            ch[0] = cast(u8, cp);
            str one;
            one.data = &ch[0];
            one.len = 1;
            str_buf_add(&sb, one);
        } else if cp < cast(u32, 256) {
            u8[3] esc;
            esc[0] = '%';
            esc[1] = *(hex.data + (cp >> 4));
            esc[2] = *(hex.data + (cp & 15));
            str e;
            e.data = &esc[0];
            e.len = 3;
            str_buf_add(&sb, e);
        } else if cp < cast(u32, 65536) {
            escape_put_u(&sb, hex, cp);
        } else {
            u32 v = cp - cast(u32, 65536);
            escape_put_u(&sb, hex, cast(u32, 0xD800) + (v >> 10));
            escape_put_u(&sb, hex, cast(u32, 0xDC00) + (v & cast(u32, 0x3FF)));
        }
    }
    Value r = new_str(vm, str_buf_to_str(&sb));
    str_buf_free(&sb);
    gc_root_reset(&vm.heap, rm);
    return r;
}

private Value nat_unescape(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 rm = gc_root_mark(&vm.heap);
    Value sv = js_to_string_value(vm, arg_at(args, argc, 0));
    gc_root(&vm.heap, sv);
    str s = sview(sv);
    str_buf sb;
    str_buf_init(&sb);
    i32 i = 0;
    while i < s.len {
        u8 c = *(s.data + i);
        if c == '%' && i + 5 < s.len && *(s.data + i + 1) == 'u'
           && hex_val(*(s.data + i + 2)) >= 0 && hex_val(*(s.data + i + 3)) >= 0
           && hex_val(*(s.data + i + 4)) >= 0 && hex_val(*(s.data + i + 5)) >= 0 {
            i32 cp = (hex_val(*(s.data + i + 2)) << 12) | (hex_val(*(s.data + i + 3)) << 8)
                   | (hex_val(*(s.data + i + 4)) << 4) | hex_val(*(s.data + i + 5));
            i += 6;
            // a high surrogate immediately followed by a low surrogate escape
            // is one astral code point (the UTF-16 pair the code units form)
            if cp >= 0xD800 && cp <= 0xDBFF && i + 5 < s.len && *(s.data + i) == '%'
               && *(s.data + i + 1) == 'u'
               && hex_val(*(s.data + i + 2)) >= 0 && hex_val(*(s.data + i + 3)) >= 0
               && hex_val(*(s.data + i + 4)) >= 0 && hex_val(*(s.data + i + 5)) >= 0 {
                i32 lo = (hex_val(*(s.data + i + 2)) << 12) | (hex_val(*(s.data + i + 3)) << 8)
                       | (hex_val(*(s.data + i + 4)) << 4) | hex_val(*(s.data + i + 5));
                if lo >= 0xDC00 && lo <= 0xDFFF {
                    cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00);
                    i += 6;
                }
            }
            wtf8_put_cp(&sb, cp);
        } else if c == '%' && i + 2 < s.len
                  && hex_val(*(s.data + i + 1)) >= 0 && hex_val(*(s.data + i + 2)) >= 0 {
            wtf8_put_cp(&sb, (hex_val(*(s.data + i + 1)) << 4) | hex_val(*(s.data + i + 2)));
            i += 3;
        } else {
            u8[1] ch;
            ch[0] = c;
            str one;
            one.data = &ch[0];
            one.len = 1;
            str_buf_add(&sb, one);
            i++;
        }
    }
    Value r = new_str(vm, str_buf_to_str(&sb));
    str_buf_free(&sb);
    gc_root_reset(&vm.heap, rm);
    return r;
}

// Deep clone for structuredClone. `keys`/`clones` map an original's
// identity to its clone so cycles and shared references are preserved.
private Value struct_clone(VM* vm, Value v, Vec<u64>* keys, Vec<Value>* clones) {
    if !value_is_cell(v) { return v; }        // int / double / bool / null / undefined
    if value_is_string(v) { return v; }       // immutable: share
    if value_is_symbol(v) || value_is_function(v) || value_is_native(v) {
        vm_throw_error(vm, ERR_TYPE, "could not be cloned");
        return value_undefined();
    }
    u64 id = v.bits;
    for i32 i = 0; i < keys.len; i++ {
        if vec_get(keys, i) == id { return vec_get(clones, i); }
    }
    if value_is_array(v) {
        JsObject* a = value_as_object(v);
        JsObject* r = js_new_array(&vm.heap, vm.array_proto);
        Value rv = value_cell(&r.head);
        gc_root(&vm.heap, rv);
        vec_push(keys, id);
        vec_push(clones, rv);
        js_array_set_length(r, a.elen);       // holes stay holes
        for i32 i = 0; i < a.elen; i++ {
            if !js_array_has(a, i) { continue; }
            Value cv = struct_clone(vm, js_array_get(a, i), keys, clones);
            if vm.has_pending { return value_undefined(); }
            js_array_set(r, i, cv);
        }
        return rv;
    }
    if value_is_map(v) {
        JsMap* m = value_as_map(v);
        JsMap* r = js_new_map(&vm.heap, m.is_set ? vm_set_proto(vm) : vm_map_proto(vm), m.is_set);
        Value rv = value_cell(&r.head);
        gc_root(&vm.heap, rv);
        vec_push(keys, id);
        vec_push(clones, rv);
        m.pinned++;
        for i32 i = 0; i < m.len; i++ {
            if !*(m.live + i) { continue; }
            Value k = struct_clone(vm, *(m.keys + i), keys, clones);
            if vm.has_pending { m.pinned--; return value_undefined(); }
            Value val = k;
            if !m.is_set {
                val = struct_clone(vm, *(m.vals + i), keys, clones);
                if vm.has_pending { m.pinned--; return value_undefined(); }
            }
            map_put(r, k, val);
        }
        m.pinned--;
        return rv;
    }
    if value_is_object(v) {
        JsObject* o = value_as_object(v);
        // Date: copy the internal timestamp into a fresh Date
        if props_get(&o.props, bi_atom(vm, "%t")) != null {
            Value ts;
            ignore js_get_prop(o, bi_atom(vm, "%t"), &ts);
            JsObject* d = js_new_object(&vm.heap, vm_date_proto(vm));
            js_set_prop(d, bi_atom(vm, "%t"), ts);
            Value dv = value_cell(&d.head);
            gc_root(&vm.heap, dv);
            vec_push(keys, id);
            vec_push(clones, dv);
            return dv;
        }
        JsObject* r = js_new_object(&vm.heap, vm.object_proto);
        Value rv = value_cell(&r.head);
        gc_root(&vm.heap, rv);
        vec_push(keys, id);
        vec_push(clones, rv);
        vm_props_order(vm, &o.props);
        for i32 i = 0; i < o.props.len; i++ {
            if !prop_enumerable(vm, o.props.items + i) { continue; }
            u32 pk = (o.props.items + i).key;
            Value pv;
            if !vm_get_prop_value(vm, v, pk, &pv) { return value_undefined(); }
            Value cv = struct_clone(vm, pv, keys, clones);
            if vm.has_pending { return value_undefined(); }
            js_set_prop(r, pk, cv);
        }
        return rv;
    }
    return v;
}

private Value nat_structured_clone(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 rm = gc_root_mark(&vm.heap);
    Value src = arg_at(args, argc, 0);
    gc_root(&vm.heap, src);
    Vec<u64> keys = vec_new<u64>(8);
    Vec<Value> clones = vec_new<Value>(8);
    Value r = struct_clone(vm, src, &keys, &clones);
    vec_free(&keys);
    vec_free(&clones);
    gc_root_reset(&vm.heap, rm);
    return r;
}

private Value nat_parseint(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 rm = gc_root_mark(&vm.heap);
    Value sv2 = js_to_string_value(vm, arg_at(args, argc, 0));
    gc_root(&vm.heap, sv2);
    str s = sview(sv2);
    gc_root_reset(&vm.heap, rm);
    i32 radix = argc > 1 ? to_int_arg(*(args + 1)) : 0;
    i32 i = 0;
    while i < s.len && is_ws_byte(*(s.data + i)) { i++; }
    f64 sign = 1.0;
    if i < s.len && (*(s.data + i) == '+' || *(s.data + i) == '-') {
        if *(s.data + i) == '-' { sign = -1.0; }
        i++;
    }
    if radix == 0 {
        radix = 10;
        if i + 1 < s.len && *(s.data + i) == '0'
            && (*(s.data + i + 1) == 'x' || *(s.data + i + 1) == 'X') {
            radix = 16;
            i += 2;
        }
    } else if radix == 16 {
        if i + 1 < s.len && *(s.data + i) == '0'
            && (*(s.data + i + 1) == 'x' || *(s.data + i + 1) == 'X') {
            i += 2;
        }
    }
    if radix < 2 || radix > 36 { return value_number(0.0 / 0.0); }
    f64 v = 0.0;
    i32 n_digits = 0;
    while i < s.len {
        u8 c = *(s.data + i);
        i32 d = -1;
        if c >= '0' && c <= '9' { d = c - '0'; }
        else if c >= 'a' && c <= 'z' { d = c - 'a' + 10; }
        else if c >= 'A' && c <= 'Z' { d = c - 'A' + 10; }
        if d < 0 || d >= radix { break; }
        v = v * radix + d;
        n_digits++;
        i++;
    }
    if n_digits == 0 { return value_number(0.0 / 0.0); }
    return js_number_value(sign * v);
}

private Value nat_parsefloat(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 rm = gc_root_mark(&vm.heap);
    Value sv2 = js_to_string_value(vm, arg_at(args, argc, 0));
    gc_root(&vm.heap, sv2);
    str s = sview(sv2);
    i32 i = 0;
    while i < s.len && is_ws_byte(*(s.data + i)) { i++; }
    i32 start = i;
    if i < s.len && (*(s.data + i) == '+' || *(s.data + i) == '-') { i++; }
    if i + 8 <= s.len && *(s.data + i) == 'I' {
        str inf;
        inf.data = s.data + i;
        inf.len = 8;
        if str_equal(inf, "Infinity") { i += 8; }
    } else {
        while i < s.len && *(s.data + i) >= '0' && *(s.data + i) <= '9' { i++; }
        if i < s.len && *(s.data + i) == '.' {
            i++;
            while i < s.len && *(s.data + i) >= '0' && *(s.data + i) <= '9' { i++; }
        }
        i32 before_exp = i;
        if i < s.len && (*(s.data + i) == 'e' || *(s.data + i) == 'E') {
            i++;
            if i < s.len && (*(s.data + i) == '+' || *(s.data + i) == '-') { i++; }
            i32 ed = 0;
            while i < s.len && *(s.data + i) >= '0' && *(s.data + i) <= '9' {
                i++;
                ed++;
            }
            if ed == 0 { i = before_exp; }
        }
    }
    str slice;
    slice.data = s.data + start;
    slice.len = i - start;
    gc_root_reset(&vm.heap, rm);
    if slice.len == 0 { return value_number(0.0 / 0.0); }
    return js_number_value(js_string_to_number(slice));
}

// The digits of av written out to `d` decimal places, with no point: "0.615"
// at d=2 gives "61". Works from the value's correctly-rounded significant
// digits, so the rounding follows the double's real value. Beyond the 17
// digits a double carries the tail is zeros, where a bignum expansion would
// keep going. Caller frees.
// av (above zero, finite) as m * 2^e with m a whole number below 2^53: double
// until nothing is left after the point, then halve while m is above 2^53, where
// a double is always even. Exact both ways.
private f64 f64_split(f64 av, i64* e_out) {
    f64 m = av;
    i64 e = 0;
    while m != floor(m) {
        m = m * 2.0;
        e = e - 1;
    }
    while m >= 9007199254740992.0 {
        m = m / 2.0;
        e = e + 1;
    }
    *e_out = e;
    return m;
}

private BigNum bn_pow10(i32 k) {
    bool ok = true;
    BigNum ten = bn_from_i64(10);
    BigNum ex = bn_from_i64(cast(i64, k));
    BigNum r = bn_pow(ten, ex, &ok);
    bn_free(&ten);
    bn_free(&ex);
    return r;
}

private BigNum bn_pow5(i32 k) {
    bool ok = true;
    BigNum five = bn_from_i64(5);
    BigNum ex = bn_from_i64(cast(i64, k));
    BigNum r = bn_pow(five, ex, &ok);
    bn_free(&five);
    bn_free(&ex);
    return r;
}

// The digits of round(av * 10^p10), exactly, for a finite av above zero and any
// p10. A double is m * 2^e with m an integer below 2^53, so av * 10^p10 is
// (m * 5^p10) * 2^(e+p10): a shift of an integer when both parts go up, and a
// fraction to round otherwise. Ties take the larger value, which is what every
// one of these formats asks for. In doubles this is only right while the product
// stays inside 53 bits, and in integers it is right for every p10 -- which is
// what the digits past the seventeenth need, whether a fixed-point format asks
// for them or a significant-digit one.
private string scaled_digits(f64 av, i32 p10) {
    if av == 0.0 { return format("{}", 0); }
    i64 small = 0;
    if scaled_small(av, p10, &small) { return format("{}", small); }
    i64 e = 0;
    f64 m = f64_split(av, &e);
    BigNum num = bn_from_i64(cast(i64, m));
    BigNum den = bn_from_i64(1);
    if p10 > 0 {
        BigNum p5 = bn_pow5(p10);
        BigNum t = bn_mul(num, p5);
        bn_free(&p5);
        bn_free(&num);
        num = t;
    } else if p10 < 0 {
        bn_free(&den);
        den = bn_pow5(0 - p10);
    }
    i64 sh = e + cast(i64, p10);
    if sh > 0 {
        BigNum t = bn_shl(num, sh);
        bn_free(&num);
        num = t;
    } else if sh < 0 {
        BigNum t = bn_shl(den, 0 - sh);
        bn_free(&den);
        den = t;
    }
    bool ok = true;
    BigNum rem;
    BigNum q = bn_divmod(num, den, &rem, &ok);
    // twice the remainder against the divisor: at or above it, the next value up
    // is the closer one, and a tie takes the larger
    BigNum twice = bn_shl(rem, 1);
    if bn_cmp(twice, den) >= 0 {
        BigNum one = bn_from_i64(1);
        BigNum inc = bn_add(q, one);
        bn_free(&one);
        bn_free(&q);
        q = inc;
    }
    string out = bn_to_str(q);
    bn_free(&twice);
    bn_free(&rem);
    bn_free(&q);
    bn_free(&num);
    bn_free(&den);
    return out;
}

// 10^e for the small non-negative e a fixed-point format asks for. Exact up to
// 22, which is as far as a double counts powers of ten exactly.
private f64[23] g_tofixed_pow10 = {
    1.0, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8, 1e9, 1e10, 1e11,
    1e12, 1e13, 1e14, 1e15, 1e16, 1e17, 1e18, 1e19, 1e20, 1e21, 1e22
};

private f64 pow10(i32 e) {
    if e >= 0 && e <= 22 { return g_tofixed_pow10[e]; }
    return pow(10.0, cast(f64, e));
}

// The next double above x, for a finite x above zero: the mantissa's low bit is
// one step, and a step at the top of a binade is the same bit pattern plus one.
private f64 next_up(f64 x) {
    u64 bits = *cast(u64*, &x);
    bits = bits + 1;
    return *cast(f64*, &bits);
}

// a * b - p, where p is the rounded product: the part the multiply dropped. A
// double always holds it exactly, and Dekker's split computes it without a fused
// multiply-add. Both halves of each operand are exact, so nothing here rounds
// except the products that are then subtracted back out.
private f64 mul_err(f64 a, f64 b, f64 p) {
    f64 c = 134217729.0;   // 2^27 + 1
    f64 a1 = c * a;
    f64 ah = a1 - (a1 - a);
    f64 al = a - ah;
    f64 b1 = c * b;
    f64 bh = b1 - (b1 - b);
    f64 bl = b - bh;
    return al * bl - (((p - ah * bh) - al * bh) - ah * bl);
}

// round(av * 10^p10) when a double can carry the answer. 10^p10 is exact for
// |p10| up to 22 and the scaled value has to stay below 2^52: past that a
// double's steps are a whole unit, so a value that is really halfway cannot be
// told from one that is not -- 631345510776.78125 times 10^4 is exactly ...812.5
// and lands on ...812, which reads as nothing to round.
//
// Scaling up is one multiply, whose dropped part (mul_err) says exactly which
// side of a halfway case the true value is on, ties included. Scaling down is a
// divide, and recovering its dropped part costs more than it saves, so anything
// within a few roundings of halfway is handed to the exact route instead.
// Answers false when the double cannot decide.
private bool scaled_small(f64 av, i32 p10, i64* out) {
    if p10 > 22 || p10 < 0 - 22 { return false; }
    bool up_scale = p10 >= 0;
    f64 scale = g_tofixed_pow10[up_scale ? p10 : 0 - p10];
    f64 x = up_scale ? av * scale : av / scale;
    if x >= 4503599627370496.0 { return false; }   // 2^52
    f64 fl = floor(x);
    f64 frac = x - fl;
    bool up = frac > 0.5;
    if up_scale {
        // a true tie takes the larger value, which is what every one of these
        // formats asks for
        if frac == 0.5 { up = mul_err(av, scale, x) >= 0.0; }
    } else {
        f64 slack = x * 8.881784197001252e-16;   // four times 2^-52
        if frac <= 0.5 + slack && frac >= 0.5 - slack { return false; }
    }
    *out = cast(i64, fl) + (up ? 1 : 0);
    return true;
}

private Value nat_num_tofixed(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    f64 v = num_this(vm, thisv);
    i32 d = to_int_arg(arg_at(args, argc, 0));
    if d < 0 || d > 100 {
        vm_throw_error(vm, ERR_RANGE, "toFixed() digits argument must be between 0 and 100");
        return value_undefined();
    }
    f64 inf = 1.0e308 * 10.0;
    f64 av = fabs(v);
    if v != v || v == inf || v == -inf || av >= 1.0e21 {
        return js_to_string_value(vm, js_number_value(v));
    }
    string digits = scaled_digits(av, d);
    str_buf sb;
    str_buf_init(&sb);
    // the sign survives a value that rounds to zero: (-0.001).toFixed(2) is
    // "-0.00", though -0 itself is not negative
    if v < 0.0 { str_buf_add(&sb, "-"); }
    str dg = digits;
    if dg.len <= d {
        str_buf_add(&sb, "0.");
        for i32 i = dg.len; i < d; i++ {
            str_buf_add(&sb, "0");
        }
        str_buf_add(&sb, dg);
    } else {
        str ip;
        ip.data = dg.data;
        ip.len = dg.len - d;
        str_buf_add(&sb, ip);
        if d > 0 {
            str_buf_add(&sb, ".");
            str fp;
            fp.data = dg.data + dg.len - d;
            fp.len = d;
            str_buf_add(&sb, fp);
        }
    }
    Value r = new_str(vm, str_buf_to_str(&sb));
    str_buf_free(&sb);
    free(digits);
    return r;
}

// The integer part of av in the given radix, appended to sb, for a value an i64
// cannot hold exactly. The part above 2^53 is a whole number of powers of two, so
// the exact integer is a shift, and the digits come out of repeated division --
// a thousand of them for the largest double in base 2.
private void big_int_radix(f64 av, i32 radix, str_buf* sb) {
    i64 e = 0;
    f64 m = f64_split(floor(av), &e);
    BigNum n = bn_from_i64(cast(i64, m));
    if e > 0 {
        BigNum up = bn_shl(n, e);
        bn_free(&n);
        n = up;
    }
    BigNum base = bn_from_i64(cast(i64, radix));
    Vec<u8> rev = vec_new<u8>(64);
    while !bn_is_zero(n) {
        bool ok = true;
        BigNum rem;
        BigNum q = bn_divmod(n, base, &rem, &ok);
        i32 d = cast(i32, bn_to_f64(rem));
        vec_push(&rev, d < 10 ? cast(u8, d + '0') : cast(u8, d - 10 + 'a'));
        bn_free(&rem);
        bn_free(&n);
        n = q;
    }
    for i32 i = rev.len - 1; i >= 0; i-- {
        u8 c = vec_get(&rev, i);
        str one;
        one.data = &c;
        one.len = 1;
        str_buf_add(sb, one);
    }
    vec_free(&rev);
    bn_free(&base);
    bn_free(&n);
}

private Value nat_num_tostring(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    f64 nval = num_this(vm, thisv);
    i32 radix = argc > 0 && !value_is_undefined(*(args)) ? to_int_arg(*(args)) : 10;
    if radix == 10 {
        return js_to_string_value(vm, js_number_value(nval));
    }
    if radix < 2 || radix > 36 {
        vm_throw_error(vm, ERR_RANGE, "radix must be between 2 and 36");
        return value_undefined();
    }
    // integer part only for non-decimal radixes
    f64 v = nval;
    if v != v { return new_str(vm, "NaN"); }
    bool neg = v < 0.0;
    f64 av0 = fabs(v);
    f64 inf0 = 1.0e308 * 10.0;
    if av0 == inf0 { return new_str(vm, neg ? "-Infinity" : "Infinity"); }
    // An integer part above 2^53 has more digits than an i64 can carry, and in
    // base 2 a thousand of them, so it is built exactly instead.
    bool big = av0 >= 9007199254740992.0;
    i64 iv = big ? 0 : cast(i64, av0);
    u8[80] buf;
    i32 n = 0;
    if !big && iv == 0 {
        buf[n] = '0';
        n++;
    }
    while iv > 0 {
        i32 d = cast(i32, iv % radix);
        u8 c = 0;
        if d < 10 { c = cast(u8, d + '0'); } else { c = cast(u8, d - 10 + 'a'); }
        buf[n] = c;
        n++;
        iv = iv / radix;
    }
    str_buf sb;
    str_buf_init(&sb);
    if neg { str_buf_add(&sb, "-"); }
    if big { big_int_radix(av0, radix, &sb); }
    for i32 i = n - 1; i >= 0; i-- {
        str one;
        one.data = &buf[i];
        one.len = 1;
        str_buf_add(&sb, one);
    }
    // Fractional digits, as many as it takes to tell this double from its
    // neighbours and no more -- the same rule the decimal side follows, and what
    // every engine prints. `delta` is half the distance to the next double, so
    // once what is left of the fraction is smaller than that, another digit would
    // say nothing about the value. The last digit is rounded up when the tail is
    // past halfway and the value it stands for is still inside the same double.
    f64 av1 = fabs(v);
    f64 frac = av1 - floor(av1);
    if frac > 0.0 {
        f64 delta = 0.5 * (next_up(av1) - av1);
        f64 tiny = 4.9406564584124654e-324;   // the smallest subnormal
        if delta < tiny { delta = tiny; }
        u8[1100] fd;
        i32 nfd = 0;
        bool round_up = false;
        if frac >= delta {
            while nfd < 1090 {
                frac = frac * cast(f64, radix);
                delta = delta * cast(f64, radix);
                i32 d = cast(i32, frac);
                if d >= radix { d = radix - 1; }
                frac = frac - cast(f64, d);
                fd[nfd] = cast(u8, d);
                nfd++;
                if frac > 0.5 || (frac == 0.5 && (d & 1) != 0) {
                    if frac + delta > 1.0 {
                        round_up = true;
                        break;
                    }
                }
                if frac < delta { break; }
            }
        }
        if round_up {
            i32 i = nfd - 1;
            while i >= 0 {
                i32 d = cast(i32, fd[i]) + 1;
                if d < radix { fd[i] = cast(u8, d); break; }
                fd[i] = 0;
                i--;
            }
            if i < 0 {
                // the carry ran off the front: the integer part takes it, which
                // only happens for a value that rounds up to the next whole one
                nfd = 0;
                str_buf_free(&sb);
                str_buf_init(&sb);
                if neg { str_buf_add(&sb, "-"); }
                f64 up = floor(av1) + 1.0;
                if up >= 9007199254740992.0 {
                    big_int_radix(up, radix, &sb);
                } else {
                    u8[80] ib;
                    i32 nib = 0;
                    i64 iv2 = cast(i64, up);
                    if iv2 == 0 { ib[nib] = '0'; nib++; }
                    while iv2 > 0 {
                        i32 d2 = cast(i32, iv2 % radix);
                        ib[nib] = d2 < 10 ? cast(u8, d2 + '0') : cast(u8, d2 - 10 + 'a');
                        nib++;
                        iv2 = iv2 / radix;
                    }
                    for i32 j = nib - 1; j >= 0; j-- {
                        str one;
                        one.data = &ib[j];
                        one.len = 1;
                        str_buf_add(&sb, one);
                    }
                }
            }
        }
        while nfd > 0 && fd[nfd - 1] == 0 { nfd--; }
        if nfd > 0 {
            str_buf_add(&sb, ".");
            for i32 i = 0; i < nfd; i++ {
                i32 d = cast(i32, fd[i]);
                u8 c = 0;
                if d < 10 { c = cast(u8, d + '0'); } else { c = cast(u8, d - 10 + 'a'); }
                str one;
                one.data = &c;
                one.len = 1;
                str_buf_add(&sb, one);
            }
        }
    }
    Value r = new_str(vm, str_buf_to_str(&sb));
    str_buf_free(&sb);
    return r;
}

// Fills digits[0..sig) with the `sig` most significant decimal digits
// of av (av > 0, finite), correctly rounded, and returns the base-10
// exponent of the leading digit. Digits beyond the 17 a double can
// carry are padded with '0'.
// The first `sig` significant digits of av (above zero, finite), and the decimal
// exponent e with 10^e <= av < 10^(e+1) once those digits are rounded. Every digit
// is a digit of the value: asking for more than a double prints is what
// toPrecision(21) and toExponential(30) do, and they used to be given zeros.
private i32 decimal_sig(f64 av, i32 sig, u8* digits) {
    // log10 only guesses where the first digit sits. The digit count corrects the
    // guess: too few digits means the guess was high, too many means it was low.
    i32 e = cast(i32, floor(log10(av)));
    string ds = scaled_digits(av, sig - 1 - e);
    str s = ds;
    i32 guard = 0;
    while s.len != sig && guard < 4 {
        if s.len > sig { e++; } else { e--; }
        free(ds);
        ds = scaled_digits(av, sig - 1 - e);
        s = ds;
        guard++;
    }
    // One digit count cannot correct: a one followed by zeros is also what the
    // place below produces when its digits round up, and then the answer belongs
    // to that place -- 17 digits of the double just below 1e-7 are
    // 9.9999999999999995e-8, not 1.0000000000000000e-7. Asking the place below
    // settles it, since a value that really is at 10^e overflows to sig+1 digits
    // there.
    bool one_then_zeros = s.len == sig && *(s.data) == '1';
    for i32 i = 1; i < s.len; i++ {
        if *(s.data + i) != '0' { one_then_zeros = false; }
    }
    if one_then_zeros {
        string below = scaled_digits(av, sig - e);
        str b = below;
        if b.len == sig {
            free(ds);
            ds = below;
            s = ds;
            e--;
        } else {
            free(below);
        }
    }
    for i32 i = 0; i < sig; i++ {
        digits[i] = i < s.len ? *(s.data + i) : cast(u8, '0');
    }
    free(ds);
    return e;
}

private Value nat_num_valueof(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    if value_is_number(thisv) { return thisv; }
    Value p;
    if wrapped_prim(vm, thisv, &p) && value_is_number(p) { return p; }
    vm_throw_error(vm, ERR_TYPE, "Number.prototype.valueOf requires that 'this' be a Number");
    return value_undefined();
}

private Value nat_num_toexponential(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    f64 v = num_this(vm, thisv);
    f64 inf = 1.0e308 * 10.0;
    if v != v { return new_str(vm, "NaN"); }
    if v == inf { return new_str(vm, "Infinity"); }
    if v == -inf { return new_str(vm, "-Infinity"); }
    bool neg = v < 0.0;
    f64 av = neg ? -v : v;
    Value fdv = arg_at(args, argc, 0);
    bool have_f = !value_is_undefined(fdv);
    i32 f = have_f ? to_int_arg(fdv) : 6;
    // the range is checked after the non-finite values have returned, which is
    // why Infinity.toExponential(101) is a string and 1.5's is an error
    if have_f && (f < 0 || f > 100) {
        vm_throw_error(vm, ERR_RANGE, "toExponential() argument must be between 0 and 100");
        return value_undefined();
    }
    i32 sig = f + 1;
    u8[128] digits;
    i32 e = 0;
    if av == 0.0 {
        for i32 i = 0; i < sig; i++ { digits[i] = '0'; }
    } else {
        e = decimal_sig(av, sig, &digits[0]);
    }
    i32 nd = sig;
    if !have_f {
        while nd > 1 && digits[nd - 1] == '0' { nd--; }
    }
    str_buf sb;
    str_buf_init(&sb);
    if neg { str_buf_add(&sb, "-"); }
    str d0;
    d0.data = &digits[0];
    d0.len = 1;
    str_buf_add(&sb, d0);
    if nd > 1 {
        str_buf_add(&sb, ".");
        str rest;
        rest.data = &digits[1];
        rest.len = nd - 1;
        str_buf_add(&sb, rest);
    }
    str_buf_add(&sb, "e");
    if e >= 0 { str_buf_add(&sb, "+"); } else { str_buf_add(&sb, "-"); }
    i32 ae = e < 0 ? -e : e;
    string es = format("{}", ae);
    str_buf_add(&sb, es);
    free(es);
    Value r = new_str(vm, str_buf_to_str(&sb));
    str_buf_free(&sb);
    return r;
}

private Value nat_num_toprecision(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value pv = arg_at(args, argc, 0);
    f64 v = num_this(vm, thisv);
    if value_is_undefined(pv) { return js_to_string_value(vm, js_number_value(v)); }
    f64 inf = 1.0e308 * 10.0;
    if v != v { return new_str(vm, "NaN"); }
    if v == inf { return new_str(vm, "Infinity"); }
    if v == -inf { return new_str(vm, "-Infinity"); }
    i32 p = to_int_arg(pv);
    if p < 1 || p > 100 {
        vm_throw_error(vm, ERR_RANGE, "toPrecision() argument must be between 1 and 100");
        return value_undefined();
    }
    bool neg = v < 0.0;
    f64 av = neg ? -v : v;
    u8[128] digits;
    i32 e = 0;
    if av == 0.0 {
        for i32 i = 0; i < p; i++ { digits[i] = '0'; }
    } else {
        e = decimal_sig(av, p, &digits[0]);
    }
    str_buf sb;
    str_buf_init(&sb);
    if neg { str_buf_add(&sb, "-"); }
    if e < -6 || e >= p {
        str d0;
        d0.data = &digits[0];
        d0.len = 1;
        str_buf_add(&sb, d0);
        if p > 1 {
            str_buf_add(&sb, ".");
            str rest;
            rest.data = &digits[1];
            rest.len = p - 1;
            str_buf_add(&sb, rest);
        }
        str_buf_add(&sb, "e");
        if e >= 0 { str_buf_add(&sb, "+"); } else { str_buf_add(&sb, "-"); }
        i32 ae = e < 0 ? -e : e;
        string es = format("{}", ae);
        str_buf_add(&sb, es);
        free(es);
    } else if e >= 0 {
        i32 ip = e + 1;
        str head;
        head.data = &digits[0];
        head.len = ip;
        str_buf_add(&sb, head);
        if ip < p {
            str_buf_add(&sb, ".");
            str tail;
            tail.data = &digits[ip];
            tail.len = p - ip;
            str_buf_add(&sb, tail);
        }
    } else {
        str_buf_add(&sb, "0.");
        for i32 i = 0; i < -e - 1; i++ { str_buf_add(&sb, "0"); }
        str all;
        all.data = &digits[0];
        all.len = p;
        str_buf_add(&sb, all);
    }
    Value r = new_str(vm, str_buf_to_str(&sb));
    str_buf_free(&sb);
    return r;
}

// Basic en-US locale: thousands grouping, up to 3 fraction digits.
private Value nat_num_tolocalestring(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    f64 v = num_this(vm, thisv);
    f64 inf = 1.0e308 * 10.0;
    if v != v { return new_str(vm, "NaN"); }
    if v == inf { return new_str(vm, "\xe2\x88\x9e"); }
    if v == -inf { return new_str(vm, "-\xe2\x88\x9e"); }
    bool neg = v < 0.0;
    f64 av = neg ? -v : v;
    if av >= 9.0e18 { return js_to_string_value(vm, thisv); }
    i64 ipart = 0;
    i32 frac = 0;
    if av >= 1.0e15 {
        ipart = cast(i64, av);
    } else {
        i64 iscaled = cast(i64, floor(av * 1000.0 + 0.5));
        ipart = iscaled / 1000;
        frac = cast(i32, iscaled % 1000);
    }
    string ips = format("{}", ipart);
    str s = ips;
    str_buf sb;
    str_buf_init(&sb);
    if neg && (ipart != 0 || frac != 0) { str_buf_add(&sb, "-"); }
    i32 nlen = s.len;
    for i32 i = 0; i < nlen; i++ {
        if i > 0 && ((nlen - i) % 3) == 0 { str_buf_add(&sb, ","); }
        str c;
        c.data = &s.data[i];
        c.len = 1;
        str_buf_add(&sb, c);
    }
    free(ips);
    if frac != 0 {
        u8[3] fb;
        fb[0] = cast(u8, '0' + (frac / 100));
        fb[1] = cast(u8, '0' + ((frac / 10) % 10));
        fb[2] = cast(u8, '0' + (frac % 10));
        i32 fl = 3;
        while fl > 0 && fb[fl - 1] == '0' { fl--; }
        str_buf_add(&sb, ".");
        str fs;
        fs.data = &fb[0];
        fs.len = fl;
        str_buf_add(&sb, fs);
    }
    Value r = new_str(vm, str_buf_to_str(&sb));
    str_buf_free(&sb);
    return r;
}

// --- Math ---------------------------------------------------------------------------

private Value math1(f64 v) {
    return js_number_value(v);
}

private Value nat_math_floor(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return math1(floor(js_to_number(arg_at(args, argc, 0))));
}
private Value nat_math_ceil(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return math1(ceil(js_to_number(arg_at(args, argc, 0))));
}
private Value nat_math_round(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    // JS rounds half toward +inf; -0.5..-0 round to -0
    f64 v = js_to_number(arg_at(args, argc, 0));
    f64 r = floor(v + 0.5);
    if r == 0.0 && v < 0.0 { return value_number(-0.0); }
    return math1(r);
}
private Value nat_math_trunc(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    f64 v = js_to_number(arg_at(args, argc, 0));
    return math1(v < 0.0 ? ceil(v) : floor(v));
}
private Value nat_math_abs(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return math1(fabs(js_to_number(arg_at(args, argc, 0))));
}
private Value nat_math_sign(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    f64 v = js_to_number(arg_at(args, argc, 0));
    if v != v { return value_number(v); }
    if v > 0.0 { return value_int(1); }
    if v < 0.0 { return value_int(-1); }
    return js_number_value(v);
}
private Value nat_math_sqrt(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return math1(sqrt(js_to_number(arg_at(args, argc, 0))));
}
private Value nat_math_cbrt(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    f64 v = js_to_number(arg_at(args, argc, 0));
    if v < 0.0 { return math1(-pow(-v, 1.0 / 3.0)); }
    return math1(pow(v, 1.0 / 3.0));
}
private Value nat_math_pow(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return math1(pow(js_to_number(arg_at(args, argc, 0)), js_to_number(arg_at(args, argc, 1))));
}
private Value nat_math_exp(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return math1(exp(js_to_number(arg_at(args, argc, 0))));
}
private Value nat_math_log(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return math1(log(js_to_number(arg_at(args, argc, 0))));
}
private Value nat_math_log2(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return math1(log2(js_to_number(arg_at(args, argc, 0))));
}
private Value nat_math_log10(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return math1(log10(js_to_number(arg_at(args, argc, 0))));
}
private Value nat_math_sin(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return math1(sin(js_to_number(arg_at(args, argc, 0))));
}
private Value nat_math_cos(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return math1(cos(js_to_number(arg_at(args, argc, 0))));
}
private Value nat_math_tan(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return math1(tan(js_to_number(arg_at(args, argc, 0))));
}
private Value nat_math_asin(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return math1(asin(js_to_number(arg_at(args, argc, 0))));
}
private Value nat_math_acos(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return math1(acos(js_to_number(arg_at(args, argc, 0))));
}
private Value nat_math_atan(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return math1(atan(js_to_number(arg_at(args, argc, 0))));
}
private Value nat_math_atan2(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return math1(atan2(js_to_number(arg_at(args, argc, 0)), js_to_number(arg_at(args, argc, 1))));
}
private Value nat_math_hypot(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    f64 sum = 0.0;
    for i32 i = 0; i < argc; i++ {
        f64 v = js_to_number(*(args + i));
        sum += v * v;
    }
    return math1(sqrt(sum));
}
private Value nat_math_sinh(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return math1(sinh(js_to_number(arg_at(args, argc, 0))));
}
private Value nat_math_cosh(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return math1(cosh(js_to_number(arg_at(args, argc, 0))));
}
private Value nat_math_tanh(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return math1(tanh(js_to_number(arg_at(args, argc, 0))));
}
private Value nat_math_asinh(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return math1(asinh(js_to_number(arg_at(args, argc, 0))));
}
private Value nat_math_acosh(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return math1(acosh(js_to_number(arg_at(args, argc, 0))));
}
private Value nat_math_atanh(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return math1(atanh(js_to_number(arg_at(args, argc, 0))));
}
private Value nat_math_log1p(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return math1(log1p(js_to_number(arg_at(args, argc, 0))));
}
private Value nat_math_expm1(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return math1(expm1(js_to_number(arg_at(args, argc, 0))));
}
private Value nat_math_fround(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    f64 v = js_to_number(arg_at(args, argc, 0));
    return math1(cast(f64, cast(f32, v)));
}
private Value nat_math_imul(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    f64 a = js_to_number(arg_at(args, argc, 0));
    f64 b = js_to_number(arg_at(args, argc, 1));
    i32 ai = a != a ? 0 : cast(i32, cast(i64, a));
    i32 bi = b != b ? 0 : cast(i32, cast(i64, b));
    i32 r = cast(i32, cast(i64, ai) * cast(i64, bi));
    return value_int(r);
}
private Value nat_math_clz32(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    f64 v = js_to_number(arg_at(args, argc, 0));
    u32 u = v != v ? 0 : cast(u32, cast(i32, cast(i64, v)));
    if u == 0 { return value_int(32); }
    i32 n = 0;
    while (u & 0x80000000) == 0 {
        n++;
        u = u << 1;
    }
    return value_int(n);
}

private Value nat_math_min(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    f64 best = 1.0e308 * 10.0;
    for i32 i = 0; i < argc; i++ {
        f64 v = js_to_number(*(args + i));
        if v != v { return value_number(v); }
        // -0 counts as smaller than +0, which `<` alone does not distinguish
        if v < best || (v == 0.0 && best == 0.0 && 1.0 / v < 0.0) { best = v; }
    }
    return js_number_value(best);
}

private Value nat_math_max(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    f64 best = -(1.0e308 * 10.0);
    for i32 i = 0; i < argc; i++ {
        f64 v = js_to_number(*(args + i));
        if v != v { return value_number(v); }
        // +0 counts as larger than -0
        if v > best || (v == 0.0 && best == 0.0 && 1.0 / best < 0.0) { best = v; }
    }
    return js_number_value(best);
}

private Value nat_math_random(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    u64 x = vm.rng;
    x = x ^ (x << 13);
    x = x ^ (x >> 7);
    x = x ^ (x << 17);
    vm.rng = x;
    f64 r = cast(f64, x >> 11) * (1.0 / 9007199254740992.0);
    return value_number(r);
}

// --- JSON -----------------------------------------------------------------------------

private void json_escape_into(str_buf* sb, str s) {
    str_buf_add(sb, "\"");
    for i32 i = 0; i < s.len; i++ {
        u8 c = *(s.data + i);
        if c == '"' { str_buf_add(sb, "\\\""); }
        else if c == '\\' { str_buf_add(sb, "\\\\"); }
        else if c == '\n' { str_buf_add(sb, "\\n"); }
        else if c == '\r' { str_buf_add(sb, "\\r"); }
        else if c == '\t' { str_buf_add(sb, "\\t"); }
        else if c == 8 { str_buf_add(sb, "\\b"); }
        else if c == 12 { str_buf_add(sb, "\\f"); }
        else if c < 0x20 {
            str_buf_add(sb, "\\u00");
            u8[2] hex;
            u8 hi = cast(u8, c >> 4);
            u8 lo = c & 15;
            hex[0] = hi < 10 ? cast(u8, hi + '0') : cast(u8, hi - 10 + 'a');
            hex[1] = lo < 10 ? cast(u8, lo + '0') : cast(u8, lo - 10 + 'a');
            str h;
            h.data = &hex[0];
            h.len = 2;
            str_buf_add(sb, h);
        } else if c == 0xED && i + 2 < s.len
            && (*(s.data + i + 1) & 0xE0) == 0xA0 {
            // A lone surrogate is stored WTF-8 style; well-formed JSON text
            // escapes it rather than emitting invalid UTF-8.
            i32 cp = ((c & 0x0F) << 12) | ((*(s.data + i + 1) & 0x3F) << 6)
                | (*(s.data + i + 2) & 0x3F);
            str_buf_add(sb, "\\u");
            u8[4] hx;
            for i32 k = 0; k < 4; k++ {
                i32 nib = (cp >> ((3 - k) * 4)) & 15;
                hx[k] = nib < 10 ? cast(u8, nib + '0') : cast(u8, nib - 10 + 'a');
            }
            str h4;
            h4.data = &hx[0];
            h4.len = 4;
            str_buf_add(sb, h4);
            i += 2;
        } else {
            str one;
            one.data = s.data + i;
            one.len = 1;
            str_buf_add(sb, one);
        }
    }
    str_buf_add(sb, "\"");
}

private void json_indent_into(str_buf* sb, str gap, i32 depth) {
    if gap.len == 0 { return; }
    str_buf_add(sb, "\n");
    for i32 i = 0; i < depth; i++ {
        str_buf_add(sb, gap);
    }
}

// Returns false when the value is unrepresentable (undefined/function).
// gap is the per-level indent string; empty means compact.
// Serialization state shared across the recursion: the optional
// replacer function, the optional array-replacer allowlist of keys,
// the indent gap, and the circular-reference guard.
struct JsonCtx {
    Value replacer;    // callable, else undefined
    Vec<u32>* allow;   // atom keys, else null (array replacer)
    str gap;
    Vec<u64>* seen;
}

// Applies toJSON(key) then the replacer function to holder[key] = v,
// returning the value to actually serialize.
private Value json_transform(VM* vm, JsonCtx* ctx, Value holder, str key, Value v) {
    if value_is_object(v) || value_is_map(v) {
        Value tj;
        if vm_get_prop_value(vm, v, atom_intern(&vm.atoms, "toJSON"), &tj) {
            if value_is_callable(tj) {
                GcString* kg = gc_new_string(&vm.heap, key);
                Value ks = value_cell(&kg.head);
                gc_root(&vm.heap, ks);
                v = vm_call_value(vm, tj, v, &ks, 1);
                if vm.has_pending { return v; }
            }
        }
        if vm.has_pending { return v; }
    }
    if value_is_callable(ctx.replacer) {
        GcString* kg = gc_new_string(&vm.heap, key);
        Value[2] a;
        a[0] = value_cell(&kg.head);
        a[1] = v;
        gc_root(&vm.heap, a[0]);
        v = vm_call_value(vm, ctx.replacer, holder, &a[0], 2);
    }
    return v;
}

// A Number, String or Boolean wrapper yields its primitive; anything else is
// left alone.
private bool json_unwrap_boxed(VM* vm, Value v, Value* out) {
    JsObject* o = value_as_object(v);
    if (o.obj_flags & (OBJF_ARRAY | OBJF_PROXY | OBJF_TYPEDARRAY)) != 0 { return false; }
    JsObject* p = o.proto;
    if p != vm.number_proto && p != vm.string_proto && p != vm.boolean_proto { return false; }
    Value f;
    if !vm_get_prop_value(vm, v, bi_atom(vm, "valueOf"), &f) { return false; }
    if !value_is_callable(f) { return false; }
    Value dummy = value_undefined();
    Value r = vm_call_value(vm, f, v, &dummy, 0);
    if vm.has_pending { return false; }
    if value_is_object(r) { return false; }
    *out = r;
    return true;
}

private bool json_write(VM* vm, str_buf* sb, Value v, JsonCtx* ctx, i32 depth) {
    str gap = ctx.gap;
    if value_is_undefined(v) || value_is_callable(v) || value_is_hole(v) {
        return false;
    }
    if value_is_bigint(v) {
        vm_throw_error(vm, ERR_TYPE, "Do not know how to serialize a BigInt");
        return false;
    }
    // A boxed primitive serializes as the primitive it wraps.
    if value_is_object(v) {
        Value prim;
        if json_unwrap_boxed(vm, v, &prim) { v = prim; }
        if vm.has_pending { return false; }
    }
    if value_is_map(v) || value_is_generator(v) {
        // a Map, Set or generator has no enumerable own properties, so it
        // serializes as an empty object rather than being skipped
        str_buf_add(sb, "{}");
        return true;
    }
    if value_is_null(v) {
        str_buf_add(sb, "null");
        return true;
    }
    if value_is_bool(v) {
        str_buf_add(sb, value_is_true(v) ? "true" : "false");
        return true;
    }
    if value_is_number(v) {
        f64 d = js_to_number(v);
        f64 inf = 1.0e308 * 10.0;
        if d != d || d == inf || d == -inf {
            str_buf_add(sb, "null");
            return true;
        }
        i32 rm = gc_root_mark(&vm.heap);
        Value ns = js_to_string_value(vm, v);
        gc_root(&vm.heap, ns);
        str_buf_add(sb, sview(ns));
        gc_root_reset(&vm.heap, rm);
        return true;
    }
    if value_is_string(v) {
        json_escape_into(sb, sview(v));
        return true;
    }
    if !value_is_object(v) { return false; }
    JsObject* o = value_as_object(v);
    Vec<u64>* seen = ctx.seen;
    u64 pid = v.bits;
    for i32 i = 0; i < seen.len; i++ {
        if vec_get(seen, i) == pid {
            vm_throw_error(vm, ERR_TYPE, "converting circular structure to JSON");
            return false;
        }
    }
    vec_push(seen, pid);
    // a proxy wrapping an array serializes as an array, reading its length and
    // elements through the traps
    bool proxied_array = (o.obj_flags & OBJF_ARRAY) == 0
        && (o.obj_flags & OBJF_PROXY) != 0 && is_array_pierced(v);
    if (o.obj_flags & OBJF_ARRAY) != 0 || proxied_array {
        i32 n = proxied_array ? al_length(vm, v) : o.elen;
        str_buf_add(sb, "[");
        for i32 i = 0; i < n; i++ {
            if i > 0 { str_buf_add(sb, ","); }
            json_indent_into(sb, gap, depth + 1);
            i32 rm = gc_root_mark(&vm.heap);
            string ks = format("{}", i);
            Value ev = proxied_array ? al_get(vm, v, i) : js_array_get(o, i);
            Value child = json_transform(vm, ctx, v, ks, ev);
            free(ks);
            gc_root(&vm.heap, child);
            bool wrote = json_write(vm, sb, child, ctx, depth + 1);
            gc_root_reset(&vm.heap, rm);
            if !wrote {
                if vm.has_pending {
                    ignore vec_pop(seen);
                    return false;
                }
                str_buf_add(sb, "null");
            }
        }
        if n > 0 { json_indent_into(sb, gap, depth); }
        str_buf_add(sb, "]");
    } else if (o.obj_flags & OBJF_TYPEDARRAY) != 0 {
        // a typed array serializes like an object keyed by its indices
        str_buf_add(sb, "{");
        i32 len = ta_len(vm, o);
        bool first = true;
        for i32 i = 0; i < len; i++ {
            i32 rm = gc_root_mark(&vm.heap);
            string ks = format("{}", i);
            u32 key = atom_intern(&vm.atoms, ks);
            free(ks);
            Value cval = json_transform(vm, ctx, v, atom_name(&vm.atoms, key), vm_ta_get(vm, o, i));
            gc_root(&vm.heap, cval);
            if value_is_undefined(cval) || value_is_callable(cval) {
                gc_root_reset(&vm.heap, rm);
                if vm.has_pending { ignore vec_pop(seen); return false; }
                continue;
            }
            str_buf sub;
            str_buf_init(&sub);
            bool wrote = json_write(vm, &sub, cval, ctx, depth + 1);
            gc_root_reset(&vm.heap, rm);
            if !wrote {
                str_buf_free(&sub);
                if vm.has_pending { ignore vec_pop(seen); return false; }
                continue;
            }
            if !first { str_buf_add(sb, ","); }
            json_indent_into(sb, gap, depth + 1);
            json_escape_into(sb, atom_name(&vm.atoms, key));
            str_buf_add(sb, gap.len > 0 ? ": " : ":");
            str_buf_add(sb, str_buf_to_str(&sub));
            str_buf_free(&sub);
            first = false;
        }
        if !first { json_indent_into(sb, gap, depth); }
        str_buf_add(sb, "}");
    } else {
        str_buf_add(sb, "{");
        bool first = true;
        // a proxy enumerates via its ownKeys + get traps, not its own props
        i32 pkrm = gc_root_mark(&vm.heap);
        JsObject* pkeys = null;
        if (o.obj_flags & OBJF_PROXY) != 0 && ctx.allow == null {
            pkeys = vm_own_keys(vm, v);
            gc_root(&vm.heap, value_cell(&pkeys.head));
        }
        // array replacer restricts (and orders) keys; otherwise own order
        if ctx.allow == null && pkeys == null { vm_props_order(vm, &o.props); }
        i32 count = ctx.allow != null ? ctx.allow.len : (pkeys != null ? pkeys.elen : o.props.len);
        for i32 i = 0; i < count; i++ {
            u32 key = 0;
            if ctx.allow != null {
                key = vec_get(ctx.allow, i);
            } else if pkeys != null {
                key = atom_intern(&vm.atoms, sview(js_array_get(pkeys, i)));
            } else {
                key = (o.props.items + i).key;
                if !prop_enumerable(vm, o.props.items + i) { continue; }
            }
            Value pval;
            if !vm_get_prop_value(vm, v, key, &pval) {
                ignore vec_pop(seen);
                return false;
            }
            i32 rm = gc_root_mark(&vm.heap);
            Value cval = json_transform(vm, ctx, v, atom_name(&vm.atoms, key), pval);
            gc_root(&vm.heap, cval);
            if value_is_undefined(cval) || value_is_callable(cval) {
                gc_root_reset(&vm.heap, rm);
                if vm.has_pending { ignore vec_pop(seen); return false; }
                continue;
            }
            str_buf sub;
            str_buf_init(&sub);
            bool wrote = json_write(vm, &sub, cval, ctx, depth + 1);
            gc_root_reset(&vm.heap, rm);
            if !wrote {
                str_buf_free(&sub);
                if vm.has_pending {
                    ignore vec_pop(seen);
                    return false;
                }
                continue;
            }
            if !first { str_buf_add(sb, ","); }
            json_indent_into(sb, gap, depth + 1);
            json_escape_into(sb, atom_name(&vm.atoms, key));
            str_buf_add(sb, gap.len > 0 ? ": " : ":");
            str_buf_add(sb, str_buf_to_str(&sub));
            str_buf_free(&sub);
            first = false;
        }
        gc_root_reset(&vm.heap, pkrm);
        if !first { json_indent_into(sb, gap, depth); }
        str_buf_add(sb, "}");
    }
    ignore vec_pop(seen);
    return true;
}

private Value nat_json_stringify(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value v = arg_at(args, argc, 0);
    i32 rm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, v);

    // replacer: a function transforms values, an array allowlists keys
    Value replacer = arg_at(args, argc, 1);
    JsonCtx ctx;
    ctx.replacer = value_undefined();
    ctx.allow = null;
    Vec<u32> allow;
    bool have_allow = false;
    if value_is_callable(replacer) {
        ctx.replacer = replacer;
    } else if value_is_array(replacer) {
        allow = vec_new<u32>(8);
        have_allow = true;
        JsObject* ra = value_as_object(replacer);
        for i32 i = 0; i < ra.elen; i++ {
            Value e = js_array_get(ra, i);
            bool ok = value_is_string(e) || value_is_number(e);
            if ok {
                i32 krm = gc_root_mark(&vm.heap);
                Value kv = value_is_string(e) ? e : js_to_string_value(vm, e);
                gc_root(&vm.heap, kv);
                u32 a = atom_intern(&vm.atoms, sview(kv));
                gc_root_reset(&vm.heap, krm);
                bool dup = false;
                for i32 j = 0; j < allow.len; j++ {
                    if vec_get(&allow, j) == a { dup = true; break; }
                }
                if !dup { vec_push(&allow, a); }
            }
        }
        ctx.allow = &allow;
    }

    // the space argument: a number of spaces or a literal string (<=10)
    str gap;
    gap.data = null;
    gap.len = 0;
    u8[10] spaces;
    Value spacev = arg_at(args, argc, 2);
    if value_is_number(spacev) {
        i32 n = to_int_arg(spacev);
        if n > 10 { n = 10; }
        for i32 i = 0; i < n; i++ { spaces[i] = ' '; }
        gap.data = &spaces[0];
        gap.len = n < 0 ? 0 : n;
    } else if value_is_string(spacev) {
        gap = sview(spacev);
        if gap.len > 10 { gap.len = 10; }
    }
    ctx.gap = gap;

    Vec<u64> seen = vec_new<u64>(8);
    ctx.seen = &seen;

    // root wrapper { "": value } so toJSON/replacer see the top value
    JsObject* wrapper = js_new_object(&vm.heap, vm.object_proto);
    Value wrapv = value_cell(&wrapper.head);
    gc_root(&vm.heap, wrapv);
    js_set_prop(wrapper, atom_intern(&vm.atoms, ""), v);
    Value root = json_transform(vm, &ctx, wrapv, "", v);
    gc_root(&vm.heap, root);

    str_buf sb;
    str_buf_init(&sb);
    bool ok = !vm.has_pending && json_write(vm, &sb, root, &ctx, 0);
    vec_free(&seen);
    if have_allow { vec_free(&allow); }
    if !ok {
        str_buf_free(&sb);
        gc_root_reset(&vm.heap, rm);
        return value_undefined();
    }
    Value r = new_str(vm, str_buf_to_str(&sb));
    str_buf_free(&sb);
    gc_root_reset(&vm.heap, rm);
    return r;
}

struct JsonParser {
    str s;
    i32 pos;
    bool failed;
}

private void json_ws(JsonParser* p) {
    while p.pos < p.s.len {
        u8 c = *(p.s.data + p.pos);
        if c == ' ' || c == '\t' || c == '\n' || c == '\r' {
            p.pos++;
        } else {
            break;
        }
    }
}

// Where the run of plain string bytes from p.pos ends: at a quote, a
// backslash or the end of the text.
private i32 json_plain_end(JsonParser* p) {
    i32 i = p.pos;
    while i < p.s.len {
        u8 d = *(p.s.data + i);
        if d == '"' || d == '\\' { break; }
        i++;
    }
    return i;
}

private Value json_parse_value(VM* vm, JsonParser* p) {
    json_ws(p);
    if p.pos >= p.s.len {
        p.failed = true;
        return value_undefined();
    }
    u8 c = *(p.s.data + p.pos);
    if c == 'n' && p.pos + 4 <= p.s.len {
        p.pos += 4;
        return value_null();
    }
    if c == 't' && p.pos + 4 <= p.s.len {
        p.pos += 4;
        return value_bool(true);
    }
    if c == 'f' && p.pos + 5 <= p.s.len {
        p.pos += 5;
        return value_bool(false);
    }
    if c == '"' {
        p.pos++;
        // most strings have no escape: the bytes up to the quote are the string
        i32 end = json_plain_end(p);
        if end < p.s.len && *(p.s.data + end) == '"' {
            Value plain = new_str(vm, str_from(p.s.data + p.pos, end - p.pos));
            p.pos = end + 1;
            return plain;
        }
        str_buf sb;
        str_buf_init(&sb);
        while p.pos < p.s.len {
            // the run up to the next quote or escape, whole
            i32 run = json_plain_end(p);
            if run > p.pos {
                str_buf_add(&sb, str_from(p.s.data + p.pos, run - p.pos));
                p.pos = run;
                if p.pos >= p.s.len { break; }
            }
            u8 d = *(p.s.data + p.pos);
            if d == '"' { break; }
            if d == '\\' && p.pos + 1 < p.s.len {
                p.pos++;
                u8 e = *(p.s.data + p.pos);
                if e == 'n' { str_buf_add(&sb, "\n"); }
                else if e == 't' { str_buf_add(&sb, "\t"); }
                else if e == 'r' { str_buf_add(&sb, "\r"); }
                else if e == 'b' {
                    u8[1] bb;
                    bb[0] = 8;
                    str one;
                    one.data = &bb[0];
                    one.len = 1;
                    str_buf_add(&sb, one);
                }
                else if e == 'f' {
                    u8[1] bb;
                    bb[0] = 12;
                    str one;
                    one.data = &bb[0];
                    one.len = 1;
                    str_buf_add(&sb, one);
                }
                else if e == 'u' && p.pos + 4 < p.s.len {
                    u32 cp = 0;
                    for i32 k = 1; k <= 4; k++ {
                        u8 h = *(p.s.data + p.pos + k);
                        i32 hv = -1;
                        if h >= '0' && h <= '9' { hv = h - '0'; }
                        else if h >= 'a' && h <= 'f' { hv = h - 'a' + 10; }
                        else if h >= 'A' && h <= 'F' { hv = h - 'A' + 10; }
                        if hv < 0 {
                            p.failed = true;
                            hv = 0;
                        }
                        cp = cp * 16 + cast(u32, hv);
                    }
                    p.pos += 4;
                    u8[4] enc;
                    i32 n = bi_utf8_encode(&enc[0], cp);
                    str es;
                    es.data = &enc[0];
                    es.len = n;
                    str_buf_add(&sb, es);
                }
                else {
                    str one;
                    one.data = p.s.data + p.pos;
                    one.len = 1;
                    str_buf_add(&sb, one);
                }
                p.pos++;
                continue;
            }
            str one;
            one.data = p.s.data + p.pos;
            one.len = 1;
            str_buf_add(&sb, one);
            p.pos++;
        }
        if p.pos >= p.s.len {
            p.failed = true;
            str_buf_free(&sb);
            return value_undefined();
        }
        p.pos++;
        Value r = new_str(vm, str_buf_to_str(&sb));
        str_buf_free(&sb);
        return r;
    }
    if c == '[' {
        p.pos++;
        JsObject* arr = js_new_array(&vm.heap, vm.array_proto);
        i32 rm = gc_root_mark(&vm.heap);
        gc_root(&vm.heap, value_cell(&arr.head));
        json_ws(p);
        i32 n = 0;
        if p.pos < p.s.len && *(p.s.data + p.pos) == ']' {
            p.pos++;
        } else {
            while !p.failed {
                Value e = json_parse_value(vm, p);
                if p.failed { break; }
                js_array_set(arr, n, e);
                n++;
                json_ws(p);
                if p.pos < p.s.len && *(p.s.data + p.pos) == ',' {
                    p.pos++;
                    continue;
                }
                if p.pos < p.s.len && *(p.s.data + p.pos) == ']' {
                    p.pos++;
                    break;
                }
                p.failed = true;
            }
        }
        gc_root_reset(&vm.heap, rm);
        return value_cell(&arr.head);
    }
    if c == '{' {
        p.pos++;
        JsObject* obj = js_new_object(&vm.heap, vm.object_proto);
        i32 rm = gc_root_mark(&vm.heap);
        gc_root(&vm.heap, value_cell(&obj.head));
        json_ws(p);
        if p.pos < p.s.len && *(p.s.data + p.pos) == '}' {
            p.pos++;
        } else {
            while !p.failed {
                json_ws(p);
                // a key without escapes goes to its atom from the text,
                // with no string made for it; interned after the value, so
                // that nothing the value allocates can find it unused
                i32 kstart = -1;
                i32 klen = 0;
                Value key = value_undefined();
                if p.pos < p.s.len && *(p.s.data + p.pos) == '"' {
                    p.pos++;
                    i32 kend = json_plain_end(p);
                    if kend < p.s.len && *(p.s.data + kend) == '"' {
                        kstart = p.pos;
                        klen = kend - p.pos;
                        p.pos = kend + 1;
                    } else {
                        p.pos--;
                    }
                }
                if kstart < 0 {
                    key = json_parse_value(vm, p);
                    if p.failed { break; }
                    if !value_is_string(key) {
                        p.failed = true;
                        break;
                    }
                    gc_root(&vm.heap, key);
                }
                json_ws(p);
                if p.pos >= p.s.len || *(p.s.data + p.pos) != ':' {
                    p.failed = true;
                    break;
                }
                p.pos++;
                Value val = json_parse_value(vm, p);
                if p.failed { break; }
                u32 katom = kstart >= 0 ? vm_atom_dyn(vm, str_from(p.s.data + kstart, klen)) : vm_atom_of_string(vm, value_as_string(key));
                js_set_prop(obj, katom, val);
                json_ws(p);
                if p.pos < p.s.len && *(p.s.data + p.pos) == ',' {
                    p.pos++;
                    continue;
                }
                if p.pos < p.s.len && *(p.s.data + p.pos) == '}' {
                    p.pos++;
                    break;
                }
                p.failed = true;
            }
        }
        gc_root_reset(&vm.heap, rm);
        return value_cell(&obj.head);
    }
    // Number. JSON's grammar is stricter than JavaScript's: no leading plus,
    // no leading zero, and every '.' and exponent must be followed by digits.
    i32 start = p.pos;
    if c == '-' { p.pos++; }
    i32 istart = p.pos;
    while p.pos < p.s.len && *(p.s.data + p.pos) >= '0' && *(p.s.data + p.pos) <= '9' { p.pos++; }
    i32 ilen = p.pos - istart;
    if ilen == 0 || (ilen > 1 && *(p.s.data + istart) == '0') {
        p.failed = true;
        return value_undefined();
    }
    if p.pos < p.s.len && *(p.s.data + p.pos) == '.' {
        p.pos++;
        i32 fstart = p.pos;
        while p.pos < p.s.len && *(p.s.data + p.pos) >= '0' && *(p.s.data + p.pos) <= '9' { p.pos++; }
        if p.pos == fstart { p.failed = true; return value_undefined(); }
    }
    if p.pos < p.s.len && (*(p.s.data + p.pos) == 'e' || *(p.s.data + p.pos) == 'E') {
        p.pos++;
        if p.pos < p.s.len && (*(p.s.data + p.pos) == '+' || *(p.s.data + p.pos) == '-') { p.pos++; }
        i32 estart = p.pos;
        while p.pos < p.s.len && *(p.s.data + p.pos) >= '0' && *(p.s.data + p.pos) <= '9' { p.pos++; }
        if p.pos == estart { p.failed = true; return value_undefined(); }
    }
    str num;
    num.data = p.s.data + start;
    num.len = p.pos - start;
    f64 d2 = js_string_to_number(num);
    if d2 != d2 {
        p.failed = true;
        return value_undefined();
    }
    return js_number_value(d2);
}

// ES InternalizeJSONProperty: revive children bottom-up, then call
// reviver.call(holder, key, val). `val` is already fetched from holder.
private Value json_revive(VM* vm, Value holder, Value keyv, Value val, Value reviver) {
    i32 rm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, holder);
    gc_root(&vm.heap, keyv);
    gc_root(&vm.heap, val);
    if value_is_array(val) {
        JsObject* arr = value_as_object(val);
        for i32 i = 0; i < arr.elen; i++ {
            string is = format("{}", i);
            Value ikey = new_str(vm, is);
            free(is);
            vm_push(vm, ikey);
            Value nv = json_revive(vm, val, ikey, js_array_get(arr, i), reviver);
            if value_is_undefined(nv) { js_array_set(arr, i, value_hole()); }
            else { js_array_set(arr, i, nv); }
            vm_pop(vm);
        }
    } else if value_is_object(val) {
        JsObject* keys = vm_own_keys(vm, val);
        vm_push(vm, value_cell(&keys.head));
        i32 n = keys.elen;
        for i32 i = 0; i < n; i++ {
            Value kv = js_array_get(keys, i);
            vm_push(vm, kv);
            u32 ka = atom_intern(&vm.atoms, sview(kv));
            Value child;
            ignore vm_get_prop_value(vm, val, ka, &child);
            Value nv = json_revive(vm, val, kv, child, reviver);
            if value_is_undefined(nv) { ignore js_delete_prop(value_as_object(val), ka); }
            else { js_set_prop(value_as_object(val), ka, nv); }
            vm_pop(vm);
        }
        vm_pop(vm);
    }
    Value[2] ca = { keyv, val };
    Value result = vm_call_value(vm, reviver, holder, &ca[0], 2);
    gc_root_reset(&vm.heap, rm);
    return result;
}

// Parses JSON `text` to a Value; sets *ok. For internal callers (require
// of a .json file, package.json). No reviver.
Value builtins_json_parse(VM* vm, str text, bool* ok) {
    i32 rm = gc_root_mark(&vm.heap);
    JsonParser p;
    p.s = text;
    p.pos = 0;
    p.failed = false;
    Value r = json_parse_value(vm, &p);
    gc_root(&vm.heap, r);
    json_ws(&p);
    *ok = !p.failed && p.pos == p.s.len;
    gc_root_reset(&vm.heap, rm);
    if !*ok { return value_undefined(); }
    return r;
}

private Value nat_json_parse(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 rm = gc_root_mark(&vm.heap);
    Value sv2 = js_to_string_value(vm, arg_at(args, argc, 0));
    gc_root(&vm.heap, sv2);
    JsonParser p;
    p.s = sview(sv2);
    p.pos = 0;
    p.failed = false;
    Value r = json_parse_value(vm, &p);
    gc_root(&vm.heap, r);
    json_ws(&p);
    if p.failed || p.pos != p.s.len {
        gc_root_reset(&vm.heap, rm);
        vm_throw_error(vm, ERR_SYNTAX, "invalid JSON");
        return value_undefined();
    }
    // optional reviver: walk the result under a { "": r } holder
    Value reviver = arg_at(args, argc, 1);
    if value_is_callable(reviver) {
        JsObject* root = js_new_object(&vm.heap, vm.object_proto);
        vm_push(vm, value_cell(&root.head));
        js_set_prop(root, bi_atom(vm, ""), r);
        r = json_revive(vm, value_cell(&root.head), new_str(vm, ""), r, reviver);
        vm_pop(vm);
    }
    gc_root_reset(&vm.heap, rm);
    return r;
}

// --- Function.prototype ------------------------------------------------------------------

// The Function constructor: the parameters and the body spelled as a
// function expression in parentheses, compiled as a script of its own,
// whose one sub-template the function is. It closes over nothing, as
// the spec has it (its scope is the global one), so a template with
// upvalues is a compile the caller cannot have asked for.
private Value nat_function_ctor(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    str_buf sb;
    str_buf_init(&sb);
    defer str_buf_free(&sb);
    str_buf_add(&sb, "(function anonymous(");
    for i32 i = 0; i + 1 < argc; i++ {
        if i > 0 { str_buf_add(&sb, ","); }
        Value s = js_to_string_value(vm, *(args + i));
        if vm.has_pending { return value_undefined(); }
        str_buf_add(&sb, gc_string_view(value_as_string(s)));
    }
    str_buf_add(&sb, "\n) {\n");
    if argc > 0 {
        Value b = js_to_string_value(vm, *(args + argc - 1));
        if vm.has_pending { return value_undefined(); }
        str_buf_add(&sb, gc_string_view(value_as_string(b)));
    }
    str_buf_add(&sb, "\n})");
    string err = str_concat("", "");
    defer free(err);
    FnTemplate* root = vm_compile_source(vm, str_buf_to_str(&sb), "Function", &err);
    if root == null {
        vm_throw_error(vm, ERR_SYNTAX, str_from(err.data, err.len));
        return value_undefined();
    }
    if root.n_subs != 1 || (*(root.subs + 0)).n_upvals != 0 {
        vm_throw_error(vm, ERR_SYNTAX, "Function constructor: not a function body");
        return value_undefined();
    }
    JsFunction* f = js_new_function(&vm.heap, *(root.subs + 0), 0);
    return value_cell(&f.head);
}

private Value nat_fn_tostring(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    if !value_is_callable(thisv) {
        vm_throw_error(vm, ERR_TYPE, "Function.prototype.toString called on a non-function");
        return value_undefined();
    }
    return vm_function_source(vm, thisv);
}

private Value nat_fn_call(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value this_arg = arg_at(args, argc, 0);
    i32 rest = argc > 1 ? argc - 1 : 0;
    return vm_call_value(vm, thisv, this_arg, args + 1, rest);
}

private Value nat_fn_apply(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value this_arg = arg_at(args, argc, 0);
    Value arr = arg_at(args, argc, 1);
    // apply(thisArg) with no list -> call with zero args
    if value_is_undefined(arr) || value_is_null(arr) {
        return vm_call_value(vm, thisv, this_arg, args, 0);
    }
    // any array-like list works (a real array, the arguments object, ...);
    // this_arraylike returns a real array directly or materializes one
    JsObject* a = this_arraylike(vm, arr);
    if a == null { return value_undefined(); }   // not array-like: it threw
    i32 rm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, value_cell(&a.head));
    Value r = vm_call_value(vm, thisv, this_arg, a.elems, a.elen);
    gc_root_reset(&vm.heap, rm);
    return r;
}

// Entry for bound wrappers: state rides in the callee's env slots.
private Value nat_bound_entry(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsNative* me = value_as_native(callee);
    vm_push(vm, me.env0);
    vm_push(vm, me.env1);
    i32 total = 0;
    if value_is_array(me.env2) {
        JsObject* pre = value_as_object(me.env2);
        for i32 i = 0; i < pre.elen; i++ {
            vm_push(vm, js_array_get(pre, i));
            total++;
        }
    }
    for i32 i = 0; i < argc; i++ {
        vm_push(vm, *(args + i));
        total++;
    }
    return vm_call_stack(vm, total);
}

private Value nat_fn_bind(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    if !value_is_callable(thisv) {
        vm_throw_error(vm, ERR_TYPE, "bind receiver is not callable");
        return value_undefined();
    }
    JsObject* pre = js_new_array(&vm.heap, vm.array_proto);
    i32 rm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, value_cell(&pre.head));
    i32 n = argc > 1 ? argc - 1 : 0;
    for i32 i = 0; i < n; i++ {
        js_array_set(pre, i, *(args + 1 + i));
    }
    // the visible name is set as a property below; the internal one stays
    // empty so toString reads "function () { [native code] }" like node's
    JsNative* w = js_new_native(&vm.heap, &nat_bound_entry, "");
    gc_barrier(&w.head, thisv);
    w.env0 = thisv;
    gc_barrier(&w.head, arg_at(args, argc, 0));
    w.env1 = arg_at(args, argc, 0);
    gc_barrier(&w.head, value_cell(&pre.head));
    w.env2 = value_cell(&pre.head);
    vm_push(vm, value_cell(&w.head));
    // a bound function reports "bound <target>" and the target's remaining arity
    Value tn;
    str base = "";
    if vm_get_prop_value(vm, thisv, vm.atom_name, &tn) && value_is_string(tn) { base = sview(tn); }
    string bn = format("bound {}", base);
    Value bnv = new_str(vm, bn);
    free(bn);
    props_set_desc(&w.props, vm.atom_name, bnv, PROP_CONFIGURABLE);
    Value tl;
    i32 blen = 0;
    if vm_get_prop_value(vm, thisv, vm.atom_length, &tl) && value_is_number(tl) {
        blen = cast(i32, js_to_number(tl)) - n;
        if blen < 0 { blen = 0; }
    }
    props_set_desc(&w.props, vm.atom_length, value_int(blen), PROP_CONFIGURABLE);
    vm_pop(vm);
    gc_root_reset(&vm.heap, rm);
    return value_cell(&w.head);
}

// --- console additions ----------------------------------------------------------------------

// console.group indents everything printed until groupEnd.
private threadlocal i32 g_console_group_depth = 0;

// Writes one formatted line, indented for any open group.
private void console_emit(VM* vm, Value s, bool to_err) {
    str view = sview(s);
    str_buf sb;
    str_buf_init(&sb);
    // lone surrogates can't go to a UTF-8 sink; show U+FFFD
    if wtf8_has_surrogate(view) {
        wtf8_sanitize_into(&sb, view);
        view = str_buf_to_str(&sb);
    }
    if g_console_group_depth > 0 {
        str_buf out;
        str_buf_init(&out);
        for i32 g = 0; g < g_console_group_depth; g++ { str_buf_add(&out, "  "); }
        // a multi-line value moves in on every line, as node does
        for i32 i = 0; i < view.len; i++ {
            u8 c = *(view.data + i);
            str_buf_add_byte(&out, c);
            if c == 10 {
                for i32 g = 0; g < g_console_group_depth; g++ { str_buf_add(&out, "  "); }
            }
        }
        str done = str_buf_to_str(&out);
        if to_err { eprint("{}\n", done); } else { print("{}\n", done); }
        str_buf_free(&out);
        str_buf_free(&sb);
        return;
    }
    if to_err { eprint("{}\n", view); } else { print("{}\n", view); }
    str_buf_free(&sb);
}

// console.log formats like util.format: a leading string with %s / %d / %j
// consumes the arguments after it. Without this a package logging
// "%s: %d" printed the specifiers.
private Value console_write(VM* vm, Value* args, i32 argc, bool to_err) {
    i32 rm = gc_root_mark(&vm.heap);
    Value s = nat_util_format(cast(void*, vm), value_undefined(), value_undefined(), args, argc);
    gc_root(&vm.heap, s);
    console_emit(vm, s, to_err);
    gc_root_reset(&vm.heap, rm);
    return value_undefined();
}

private Value nat_console_log(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return console_write(as_vm(vmp), args, argc, false);
}

private Value nat_console_warn(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return console_write(as_vm(vmp), args, argc, true);
}

private Value nat_console_info(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return console_write(as_vm(vmp), args, argc, false);
}

// console.dir shows one value the way the inspector does, and ignores the
// format specifiers.
private Value nat_console_dir(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 rm = gc_root_mark(&vm.heap);
    Value s = util_inspect_value(vm, arg_at(args, argc, 0));
    gc_root(&vm.heap, s);
    console_emit(vm, s, false);
    gc_root_reset(&vm.heap, rm);
    return value_undefined();
}

private Value nat_console_assert(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    if argc > 0 && js_truthy(*(args)) { return value_undefined(); }
    i32 rm = gc_root_mark(&vm.heap);
    str_buf out;
    str_buf_init(&out);
    str_buf_add(&out, "Assertion failed");
    if argc > 1 {
        Value rest = nat_util_format(vmp, callee, thisv, args + 1, argc - 1);
        gc_root(&vm.heap, rest);
        // A message reads as one sentence and takes the colon. Anything else
        // is just another value to show, so it only gets a space.
        str_buf_add(&out, value_is_string(*(args + 1)) ? ": " : " ");
        str_buf_add(&out, sview(rest));
    }
    Value line = new_str(vm, str_buf_to_str(&out));
    gc_root(&vm.heap, line);
    str_buf_free(&out);
    console_emit(vm, line, true);
    gc_root_reset(&vm.heap, rm);
    return value_undefined();
}

// Label bookkeeping for count() and time() hangs off the console object, so
// it needs no root of its own.
private JsObject* console_store(VM* vm, str slot) {
    Value* cv = intmap_get<Value>(&vm.globals, bi_atom(vm, "console"));
    if cv == null || !value_is_object(*cv) { return null; }
    JsObject* con = value_as_object(*cv);
    Value* have = props_get(&con.props, bi_atom(vm, slot));
    if have != null && value_is_object(*have) { return value_as_object(*have); }
    JsObject* m = js_new_object(&vm.heap, null);
    props_set_desc(&con.props, bi_atom(vm, slot), value_cell(&m.head), 0);
    return m;
}

private str console_label(VM* vm, Value* args, i32 argc, Value* keep) {
    if argc == 0 || value_is_undefined(*(args)) { return "default"; }
    *keep = js_to_string_value(vm, *(args));
    return sview(*keep);
}

private Value nat_console_count(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 rm = gc_root_mark(&vm.heap);
    Value keep = value_undefined();
    str label = console_label(vm, args, argc, &keep);
    gc_root(&vm.heap, keep);
    JsObject* m = console_store(vm, "%counts");
    if m == null {
        gc_root_reset(&vm.heap, rm);
        return value_undefined();
    }
    u32 key = bi_atom(vm, label);
    Value* cur = props_get(&m.props, key);
    i32 n = cur == null ? 1 : value_as_int(*cur) + 1;
    props_set_desc(&m.props, key, value_int(n), 0);
    str_buf out;
    str_buf_init(&out);
    str_buf_add(&out, label);
    str_buf_add(&out, ": ");
    util_append_num(vm, &out, cast(f64, n));
    Value line = new_str(vm, str_buf_to_str(&out));
    gc_root(&vm.heap, line);
    str_buf_free(&out);
    console_emit(vm, line, false);
    gc_root_reset(&vm.heap, rm);
    return value_undefined();
}

private Value nat_console_count_reset(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 rm = gc_root_mark(&vm.heap);
    Value keep = value_undefined();
    str label = console_label(vm, args, argc, &keep);
    gc_root(&vm.heap, keep);
    JsObject* m = console_store(vm, "%counts");
    if m != null { ignore props_remove(&m.props, bi_atom(vm, label)); }
    gc_root_reset(&vm.heap, rm);
    return value_undefined();
}

private Value nat_console_group(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    if argc > 0 { ignore console_write(vm, args, argc, false); }
    g_console_group_depth++;
    return value_undefined();
}

private Value nat_console_group_end(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    if g_console_group_depth > 0 { g_console_group_depth--; }
    return value_undefined();
}

private Value nat_console_time(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 rm = gc_root_mark(&vm.heap);
    Value keep = value_undefined();
    str label = console_label(vm, args, argc, &keep);
    gc_root(&vm.heap, keep);
    JsObject* m = console_store(vm, "%times");
    if m != null { props_set_desc(&m.props, bi_atom(vm, label), value_number(vm_now_millis(vm)), 0); }
    gc_root_reset(&vm.heap, rm);
    return value_undefined();
}

// The duration is real time, so nothing can pin its digits.
private Value console_time_report(VM* vm, Value* args, i32 argc, bool finish) {
    i32 rm = gc_root_mark(&vm.heap);
    Value keep = value_undefined();
    str label = console_label(vm, args, argc, &keep);
    gc_root(&vm.heap, keep);
    JsObject* m = console_store(vm, "%times");
    if m == null {
        gc_root_reset(&vm.heap, rm);
        return value_undefined();
    }
    u32 key = bi_atom(vm, label);
    Value* start = props_get(&m.props, key);
    if start == null {
        gc_root_reset(&vm.heap, rm);
        return value_undefined();
    }
    f64 ms = vm_now_millis(vm) - js_to_number(*start);
    if finish { ignore props_remove(&m.props, key); }
    str_buf out;
    str_buf_init(&out);
    str_buf_add(&out, label);
    str_buf_add(&out, ": ");
    util_append_num(vm, &out, ms);
    str_buf_add(&out, "ms");
    Value line = new_str(vm, str_buf_to_str(&out));
    gc_root(&vm.heap, line);
    str_buf_free(&out);
    console_emit(vm, line, false);
    gc_root_reset(&vm.heap, rm);
    return value_undefined();
}

private Value nat_console_time_end(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return console_time_report(as_vm(vmp), args, argc, true);
}

private Value nat_console_time_log(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return console_time_report(as_vm(vmp), args, argc, false);
}

private Value nat_console_trace(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 rm = gc_root_mark(&vm.heap);
    str_buf out;
    str_buf_init(&out);
    str_buf_add(&out, "Trace");
    if argc > 0 {
        Value rest = nat_util_format(vmp, callee, thisv, args, argc);
        gc_root(&vm.heap, rest);
        str_buf_add(&out, ": ");
        str_buf_add(&out, sview(rest));
    }
    Value line = new_str(vm, str_buf_to_str(&out));
    gc_root(&vm.heap, line);
    str_buf_free(&out);
    console_emit(vm, line, true);
    gc_root_reset(&vm.heap, rm);
    return value_undefined();
}

// --- Errors ------------------------------------------------------------------------------------

private Value error_ctor_impl(VM* vm, Value thisv, Value* args, i32 argc, i32 kind) {
    JsObject* target = null;
    if value_is_object(thisv) {
        target = value_as_object(thisv);
    } else {
        target = js_new_object(&vm.heap, vm.error_protos[kind]);
    }
    i32 rm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, value_cell(&target.head));
    Value mv = arg_at(args, argc, 0);
    str msg = "";
    bool has_msg = false;
    if !value_is_undefined(mv) {
        Value ms = js_to_string_value(vm, mv);
        gc_root(&vm.heap, ms);
        props_set_desc(&target.props, vm.atom_message, ms,
            PROP_WRITABLE | PROP_CONFIGURABLE);
        msg = sview(ms);
        has_msg = true;
    }
    // options.cause -> error.cause (own property of the options object)
    Value optv = arg_at(args, argc, 1);
    if value_is_object(optv) {
        Prop* ce = props_entry(&value_as_object(optv).props, bi_atom(vm, "cause"));
        if ce != null {
            props_set_desc(&target.props, bi_atom(vm, "cause"), ce.val,
                PROP_WRITABLE | PROP_CONFIGURABLE);
        }
    }
    // .stack, using the error's resolved name
    Value namev = value_undefined();
    ignore vm_get_prop_value(vm, value_cell(&target.head), vm.atom_name, &namev);
    str nm = "Error";
    if value_is_string(namev) { nm = sview(namev); }
    Value stack = vm_error_stack(vm, nm, msg, has_msg);
    props_set_desc(&target.props, bi_atom(vm, "stack"), stack,
        PROP_WRITABLE | PROP_CONFIGURABLE);
    gc_root_reset(&vm.heap, rm);
    return value_cell(&target.head);
}

// Error.captureStackTrace(target[, constructorOpt]): gives `target` a stack
// as if it had been thrown where the call is, with the frames from
// constructorOpt inwards left out. The header reads from the target's own
// name and message, so a half-built custom error still says what it is.
private Value nat_error_capture_stack(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value target = arg_at(args, argc, 0);
    if !value_is_object(target) {
        vm_throw_error(vm, ERR_TYPE, "Error.captureStackTrace requires an object");
        return value_undefined();
    }
    i32 rm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, target);
    Value namev;
    str nm = "Error";
    if vm_get_prop_value(vm, target, vm.atom_name, &namev) && value_is_string(namev) {
        nm = sview(namev);
    }
    Value msgv;
    str msg = "";
    bool has_msg = false;
    if vm_get_prop_value(vm, target, vm.atom_message, &msgv) && value_is_string(msgv) {
        msg = sview(msgv);
        has_msg = msg.len > 0;
    }
    Value stack = vm_error_stack_below(vm, nm, msg, has_msg, arg_at(args, argc, 1));
    gc_root(&vm.heap, stack);
    props_set_desc(&value_as_object(target).props, bi_atom(vm, "stack"), stack,
        PROP_WRITABLE | PROP_CONFIGURABLE);
    gc_root_reset(&vm.heap, rm);
    return value_undefined();
}

private Value nat_error_limit_get(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return value_int(as_vm(vmp).stack_limit);
}

private Value nat_error_limit_set(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    f64 n = js_to_number(arg_at(args, argc, 0));
    if n != n { n = 0.0; }
    if n < 0.0 { n = 0.0; }
    if n > 1000000.0 { n = 1000000.0; }
    vm.stack_limit = cast(i32, n);
    return value_undefined();
}

private Value nat_error_ctor(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return error_ctor_impl(as_vm(vmp), thisv, args, argc, ERR_ERROR);
}
private Value nat_typeerror_ctor(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return error_ctor_impl(as_vm(vmp), thisv, args, argc, ERR_TYPE);
}
private Value nat_rangeerror_ctor(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return error_ctor_impl(as_vm(vmp), thisv, args, argc, ERR_RANGE);
}
private Value nat_referror_ctor(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return error_ctor_impl(as_vm(vmp), thisv, args, argc, ERR_REF);
}
private Value nat_syntaxerror_ctor(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return error_ctor_impl(as_vm(vmp), thisv, args, argc, ERR_SYNTAX);
}
private Value nat_evalerror_ctor(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return error_ctor_impl(as_vm(vmp), thisv, args, argc, ERR_EVAL);
}
private Value nat_urierror_ctor(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return error_ctor_impl(as_vm(vmp), thisv, args, argc, ERR_URI);
}

// AggregateError(errors, message, options): the errors iterable becomes an own
// non-enumerable `errors` array, and the remaining arguments behave as they do
// for any other error.
private Value nat_aggregateerror_ctor(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 rm = gc_root_mark(&vm.heap);
    JsObject* list = js_new_array(&vm.heap, vm.array_proto);
    gc_root(&vm.heap, value_cell(&list.head));
    Value errsv = arg_at(args, argc, 0);
    if !bi_nullish(errsv) {
        Value it;
        if vm_get_iterator(vm, errsv, &it) {
            gc_root(&vm.heap, it);
            while true {
                Value e;
                bool done;
                if !vm_iter_next(vm, it, &e, &done) { break; }
                if done { break; }
                js_array_set(list, list.elen, e);
            }
        }
        if vm.has_pending { gc_root_reset(&vm.heap, rm); return value_undefined(); }
    }
    // the message and options arguments sit one slot along
    Value[2] rest = { arg_at(args, argc, 1), arg_at(args, argc, 2) };
    Value r = error_ctor_impl(vm, thisv, &rest[0], 2, ERR_AGGREGATE);
    if value_is_object(r) {
        props_set_desc(&value_as_object(r).props, bi_atom(vm, "errors"),
            value_cell(&list.head), PROP_WRITABLE | PROP_CONFIGURABLE);
    }
    gc_root_reset(&vm.heap, rm);
    return r;
}

private Value nat_error_tostring(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    if !value_is_object(thisv) { return new_str(vm, "Error"); }
    JsObject* o = value_as_object(thisv);
    Value nv = value_undefined();
    Value mv = value_undefined();
    ignore js_get_prop(o, vm.atom_name, &nv);
    ignore js_get_prop(o, vm.atom_message, &mv);
    i32 rm = gc_root_mark(&vm.heap);
    str name = "Error";
    if value_is_string(nv) { name = sview(nv); }
    str msg = "";
    if value_is_string(mv) { msg = sview(mv); }
    str_buf sb;
    str_buf_init(&sb);
    // an empty name yields the bare message, and vice versa
    if name.len == 0 {
        str_buf_add(&sb, msg);
    } else {
        str_buf_add(&sb, name);
        if msg.len > 0 {
            str_buf_add(&sb, ": ");
            str_buf_add(&sb, msg);
        }
    }
    Value r = new_str(vm, str_buf_to_str(&sb));
    str_buf_free(&sb);
    gc_root_reset(&vm.heap, rm);
    return r;
}

// --- Symbol -----------------------------------------------------------------------

// BigInt(x): from a BigInt (passthrough), integer Number, boolean, or
// decimal string.
private Value nat_bigint_ctor(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value x = arg_at(args, argc, 0);
    if value_is_bigint(x) { return x; }
    bool ok = true;
    BigNum bn;
    if value_is_bool(x) {
        bn = bn_from_i64(value_is_true(x) ? 1 : 0);
    } else if value_is_number(x) {
        f64 d = js_to_number(x);
        f64 inf = 1.0e308 * 10.0;
        if d != d || d == inf || d == -inf || d != floor(d) {
            vm_throw_error(vm, ERR_RANGE, "The number is not a safe integer");
            return value_undefined();
        }
        bn = bn_from_i64(cast(i64, d));
    } else if value_is_string(x) {
        str s = sview(x);
        // an empty (or all-blank) string is 0n
        bn = bn_from_str(s, &ok);
        if !ok {
            i32 a = 0;
            while a < s.len && (*(s.data + a) == ' ' || *(s.data + a) == '\t') { a++; }
            if a >= s.len { bn = bn_from_i64(0); ok = true; }
        }
        if !ok {
            vm_throw_error(vm, ERR_SYNTAX, "Cannot convert string to a BigInt");
            return value_undefined();
        }
    } else {
        vm_throw_error(vm, ERR_TYPE, "Cannot convert value to a BigInt");
        return value_undefined();
    }
    GcBigInt* g = js_new_bigint(&vm.heap, bn);
    bn_free(&bn);
    return value_cell(&g.head);
}

private Value nat_bigint_tostring(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value self = thisv;
    if !value_is_bigint(self) {
        Value p;
        if wrapped_prim(vm, self, &p) && value_is_bigint(p) { self = p; }
    }
    if !value_is_bigint(self) {
        vm_throw_error(vm, ERR_TYPE, "BigInt.prototype.toString requires that 'this' be a BigInt");
        return value_undefined();
    }
    BigNum v = bigint_view(value_as_bigint(self));
    Value radv = arg_at(args, argc, 0);
    i32 radix = 10;
    if !value_is_undefined(radv) { radix = to_int_arg(radv); }
    if radix < 2 || radix > 36 {
        vm_throw_error(vm, ERR_RANGE, "toString() radix must be between 2 and 36");
        return value_undefined();
    }
    if radix == 10 {
        string s = bn_to_str(v);
        Value r = new_str(vm, s);
        free(s);
        return r;
    }
    // repeated division by the radix, least-significant digit first
    str digits = "0123456789abcdefghijklmnopqrstuvwxyz";
    str_buf sb;
    str_buf_init(&sb);
    BigNum acc = bn_copy(v);
    bool neg = acc.neg;
    acc.neg = false;
    BigNum rad = bn_from_i64(cast(i64, radix));
    if bn_is_zero(acc) { str_buf_add_byte(&sb, cast(u8, '0')); }
    while !bn_is_zero(acc) {
        BigNum rem;
        bool ok;
        BigNum q = bn_divmod(acc, rad, &rem, &ok);
        if !ok { bn_free(&rem); bn_free(&q); break; }
        string ds = bn_to_str(rem);
        str dv = ds;
        i32 d = 0;
        for i32 i = 0; i < dv.len; i++ { d = d * 10 + (cast(i32, *(dv.data + i)) - cast(i32, '0')); }
        free(ds);
        str_buf_add_byte(&sb, *(digits.data + d));
        bn_free(&rem);
        bn_free(&acc);
        acc = q;
    }
    bn_free(&acc);
    bn_free(&rad);
    // digits came out reversed
    str body = str_buf_to_str(&sb);
    str_buf out;
    str_buf_init(&out);
    if neg { str_buf_add_byte(&out, cast(u8, '-')); }
    for i32 i = body.len - 1; i >= 0; i-- { str_buf_add_byte(&out, *(body.data + i)); }
    Value r = new_str(vm, str_buf_to_str(&out));
    str_buf_free(&out);
    str_buf_free(&sb);
    return r;
}

private Value nat_bigint_valueof(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    if value_is_bigint(thisv) { return thisv; }
    Value p;
    if wrapped_prim(vm, thisv, &p) && value_is_bigint(p) { return p; }
    vm_throw_error(vm, ERR_TYPE, "BigInt.prototype.valueOf requires that 'this' be a BigInt");
    return value_undefined();
}

private Value nat_symbol_ctor(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value desc = arg_at(args, argc, 0);
    if !value_is_undefined(desc) {
        desc = js_to_string_value(vm, desc);
    }
    return vm_new_symbol(vm, desc);
}

private Value nat_symbol_tostring(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    if !value_is_symbol(thisv) { return new_str(vm, "Symbol()"); }
    JsSymbol* sy = value_as_symbol(thisv);
    str_buf sb;
    str_buf_init(&sb);
    str_buf_add(&sb, "Symbol(");
    if value_is_string(sy.desc) { str_buf_add(&sb, sview(sy.desc)); }
    str_buf_add(&sb, ")");
    Value r = new_str(vm, str_buf_to_str(&sb));
    str_buf_free(&sb);
    return r;
}

private Value nat_symbol_valueof(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return thisv;
}

// Symbol.prototype.description getter: the symbol's description or undefined.
private Value nat_symbol_description(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    if !value_is_symbol(thisv) { return value_undefined(); }
    return value_as_symbol(thisv).desc;
}

// Symbol.for(key): the shared registered symbol for `key` (stringified),
// created on first use so Symbol.for(k) === Symbol.for(k).
private Value nat_symbol_for(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    // The key is rooted before the registry is built, not after: creating the
    // registry allocates, and a key held only in a caller's local would not
    // survive a collection there.
    i32 rm = gc_root_mark(&vm.heap);
    Value kv = js_to_string_value(vm, arg_at(args, argc, 0));
    gc_root(&vm.heap, kv);
    if vm.symbol_registry == null {
        vm.symbol_registry = js_new_object(&vm.heap, null);
    }
    u32 a = atom_intern(&vm.atoms, sview(kv));
    Value existing;
    if js_get_prop(vm.symbol_registry, a, &existing) {
        gc_root_reset(&vm.heap, rm);
        return existing;
    }
    Value sym = vm_new_symbol(vm, kv);
    gc_root(&vm.heap, sym);
    js_set_prop(vm.symbol_registry, a, sym);
    gc_root_reset(&vm.heap, rm);
    return sym;
}

// Symbol.keyFor(sym): the registry key if `sym` came from Symbol.for, else
// undefined. Reverse-scans the registry by symbol identity.
private Value nat_symbol_key_for(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value sv = arg_at(args, argc, 0);
    if !value_is_symbol(sv) {
        vm_throw_error(vm, ERR_TYPE, "Symbol.keyFor requires a symbol argument");
        return value_undefined();
    }
    if vm.symbol_registry == null { return value_undefined(); }
    u32 id = value_as_symbol(sv).id;
    JsObject* reg = vm.symbol_registry;
    for i32 i = 0; i < reg.props.len; i++ {
        Value pv = (reg.props.items + i).val;
        if value_is_symbol(pv) && value_as_symbol(pv).id == id {
            return value_as_symbol(sv).desc;   // desc holds the registry key
        }
    }
    return value_undefined();
}

// --- array / string iterators ------------------------------------------------------

// The interned decimal-string key for a small array index.
private u32 index_atom(VM* vm, i32 i) {
    u8[16] buf;
    i32 n = 0;
    if i <= 0 {
        buf[0] = cast(u8, 48);   // '0'
        n = 1;
    } else {
        i32 v = i;
        while v > 0 { buf[n] = cast(u8, 48 + v % 10); n++; v = v / 10; }
        i32 a = 0;
        i32 b = n - 1;
        while a < b { u8 t = buf[a]; buf[a] = buf[b]; buf[b] = t; a++; b--; }
    }
    str s;
    s.data = &buf[0];
    s.len = n;
    return atom_intern(&vm.atoms, s);
}

private Value nat_arr_iter_next(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsNative* me = value_as_native(callee);
    Value src = me.env0;
    i32 i = value_as_int(me.env1);
    JsObject* r = js_new_object(&vm.heap, vm.object_proto);
    vm_push(vm, value_cell(&r.head));
    i32 len = 0;
    if value_is_array(src) { len = value_as_object(src).elen; }
    else if value_is_string(src) { len = value_as_string(src).len; }
    else if value_is_object(src) {
        // generic array-like (e.g. the arguments object): read `length`
        Value lv;
        if vm_get_prop_value(vm, src, vm.atom_length, &lv) { len = cast(i32, js_to_number(lv)); }
    }
    if i >= len {
        js_set_prop(r, vm_atom(vm, "value"), value_undefined());
        js_set_prop(r, vm_atom(vm, "done"), value_bool(true));
    } else {
        me.env1 = value_int(i + 1);
        i32 kind = value_is_int(me.env2) ? value_as_int(me.env2) : 0;
        Value elem;
        if value_is_array(src) {
            elem = js_array_get(value_as_object(src), i);
        } else if value_is_string(src) {
            // strings iterate by code point; `i` is a byte offset
            str view = gc_string_view(value_as_string(src));
            i32 n;
            ignore utf8_decode(view, i, &n);
            me.env1 = value_int(i + n);
            str one;
            one.data = view.data + i;
            one.len = n;
            elem = new_str(vm, one);
        } else {
            // generic array-like: read the i-th indexed property (env1 already i+1)
            Value ev;
            elem = vm_get_prop_value(vm, src, index_atom(vm, i), &ev) ? ev : value_undefined();
        }
        Value outv = elem;
        if kind == 1 {
            outv = value_int(i);
        } else if kind == 2 {
            vm_push(vm, elem);
            JsObject* pair = js_new_array(&vm.heap, vm.array_proto);
            vm_push(vm, value_cell(&pair.head));
            js_array_set(pair, 0, value_int(i));
            js_array_set(pair, 1, elem);
            outv = value_cell(&pair.head);
            vm.sp -= 2;
        }
        js_set_prop(r, vm_atom(vm, "value"), outv);
        js_set_prop(r, vm_atom(vm, "done"), value_bool(false));
    }
    return vm_pop_ret(vm, value_cell(&r.head));
}

private Value nat_return_this(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return thisv;
}

// --- iterator helpers -------------------------------------------------------
//
// Every iterator inherits one shared prototype, and that is where map, filter,
// take, drop and flatMap live, next to the methods that run an iterator down.
// The first five are lazy: they hand back a helper holding the iterator they
// read from, and pull nothing until next() is called.

const i32 IH_MAP = 0;
const i32 IH_FILTER = 1;
const i32 IH_TAKE = 2;
const i32 IH_DROP = 3;
const i32 IH_FLATMAP = 4;

// A helper's state lives in properties whose names start with '%', which keeps
// them out of enumeration.
private Value ih_get(VM* vm, Value h, str name) {
    Value res;
    if !js_get_prop(value_as_object(h), bi_atom(vm, name), &res) { return value_undefined(); }
    return res;
}

private void ih_set(VM* vm, Value h, str name, Value v) {
    js_set_prop(value_as_object(h), bi_atom(vm, name), v);
}

private void ih_finish(VM* vm, Value h) {
    ih_set(vm, h, "%done", value_bool(true));
    ih_set(vm, h, "%src", value_undefined());
    ih_set(vm, h, "%in", value_undefined());
}

// Closing a source we are done with. Whatever completion we were already
// carrying survives, so a throw from the body is not replaced by return().
private void ih_close(VM* vm, Value it) {
    if !value_is_reference(it) { return; }
    bool had = vm.has_pending;
    Value keep = vm.pending;
    vm.has_pending = false;
    vm.pending = value_undefined();
    i32 rm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, keep);
    gc_root(&vm.heap, it);
    Value m;
    if vm_get_prop_value(vm, it, bi_atom(vm, "return"), &m) && value_is_callable(m) {
        Value dummy = value_undefined();
        ignore vm_call_value(vm, m, it, &dummy, 0);
    }
    gc_root_reset(&vm.heap, rm);
    if had {
        vm.has_pending = true;
        vm.pending = keep;
    }
}

// These are methods on the iterator itself, so any object with a next()
// qualifies: a hand-written iterator works as well as a built-in one.
private bool ih_this(VM* vm, Value thisv) {
    if value_is_reference(thisv) { return true; }
    vm_throw_error(vm, ERR_TYPE, "iterator method called on a non-object");
    return false;
}

private Value ih_new(VM* vm, Value src, Value cb, i32 kind, f64 lim) {
    i32 rm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, src);
    gc_root(&vm.heap, cb);
    JsObject* h = js_new_object(&vm.heap, vm.iter_helper_proto);
    Value hv = value_cell(&h.head);
    gc_root(&vm.heap, hv);
    ih_set(vm, hv, "%src", src);
    ih_set(vm, hv, "%cb", cb);
    ih_set(vm, hv, "%kind", value_int(kind));
    ih_set(vm, hv, "%i", value_int(0));
    ih_set(vm, hv, "%lim", js_number_value(lim));
    gc_root_reset(&vm.heap, rm);
    return hv;
}

// What flatMap accepts back from its callback: an object, then its
// Symbol.iterator if it has one. A primitive is refused, a string included.
private bool ih_flatten(VM* vm, Value v, Value* res) {
    if !value_is_reference(v) {
        vm_throw_error(vm, ERR_TYPE, "flatMap expects an iterable, not a primitive");
        return false;
    }
    Value m;
    if !vm_get_prop_value(vm, v, vm_sym_iterator_id(vm), &m) { return false; }
    if value_is_callable(m) {
        Value dummy = value_undefined();
        *res = vm_call_value(vm, m, v, &dummy, 0);
        return !vm.has_pending;
    }
    *res = v;
    return true;
}

private Value nat_ih_next(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    if !value_is_object(thisv) {
        vm_throw_error(vm, ERR_TYPE, "next on a non-helper");
        return value_undefined();
    }
    i32 rm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, thisv);
    if js_truthy(ih_get(vm, thisv, "%done")) {
        gc_root_reset(&vm.heap, rm);
        return gen_result(vm, value_undefined(), true);
    }
    Value src = ih_get(vm, thisv, "%src");
    gc_root(&vm.heap, src);
    Value cb = ih_get(vm, thisv, "%cb");
    gc_root(&vm.heap, cb);
    i32 kind = value_as_int(ih_get(vm, thisv, "%kind"));
    f64 lim = js_to_number(ih_get(vm, thisv, "%lim"));

    // take stops on its own count, without pulling again
    if kind == IH_TAKE && lim <= 0.0 {
        ih_finish(vm, thisv);
        ih_close(vm, src);
        gc_root_reset(&vm.heap, rm);
        if vm.has_pending { return value_undefined(); }
        return gen_result(vm, value_undefined(), true);
    }
    // drop skips its prefix on the first pull, not when it was created
    if kind == IH_DROP {
        while lim > 0.0 {
            Value dv;
            bool ddone;
            if !vm_iter_next(vm, src, &dv, &ddone) {
                ih_finish(vm, thisv);
                gc_root_reset(&vm.heap, rm);
                return value_undefined();
            }
            if ddone {
                ih_finish(vm, thisv);
                gc_root_reset(&vm.heap, rm);
                return gen_result(vm, value_undefined(), true);
            }
            lim = lim - 1.0;
        }
        ih_set(vm, thisv, "%lim", js_number_value(0.0));
    }

    i32 guard = 0;
    while guard < 1000000000 {
        guard++;
        // flatMap drains the inner iterator before pulling from the source
        if kind == IH_FLATMAP {
            Value inner = ih_get(vm, thisv, "%in");
            if value_is_reference(inner) {
                gc_root(&vm.heap, inner);
                Value iv;
                bool idone;
                if !vm_iter_next(vm, inner, &iv, &idone) {
                    ih_finish(vm, thisv);
                    ih_close(vm, src);
                    gc_root_reset(&vm.heap, rm);
                    return value_undefined();
                }
                if !idone {
                    Value res = gen_result(vm, iv, false);
                    gc_root_reset(&vm.heap, rm);
                    return res;
                }
                ih_set(vm, thisv, "%in", value_undefined());
            }
        }
        Value v;
        bool done;
        if !vm_iter_next(vm, src, &v, &done) {
            ih_finish(vm, thisv);
            gc_root_reset(&vm.heap, rm);
            return value_undefined();
        }
        if done {
            ih_finish(vm, thisv);
            gc_root_reset(&vm.heap, rm);
            return gen_result(vm, value_undefined(), true);
        }
        gc_root(&vm.heap, v);
        if kind == IH_TAKE {
            ih_set(vm, thisv, "%lim", js_number_value(lim - 1.0));
            Value res = gen_result(vm, v, false);
            gc_root_reset(&vm.heap, rm);
            return res;
        }
        if kind == IH_DROP {
            Value res = gen_result(vm, v, false);
            gc_root_reset(&vm.heap, rm);
            return res;
        }
        f64 idx = js_to_number(ih_get(vm, thisv, "%i"));
        ih_set(vm, thisv, "%i", js_number_value(idx + 1.0));
        Value[2] ca = { v, js_number_value(idx) };
        Value mapped = vm_call_value(vm, cb, value_undefined(), &ca[0], 2);
        if vm.has_pending {
            ih_finish(vm, thisv);
            ih_close(vm, src);
            gc_root_reset(&vm.heap, rm);
            return value_undefined();
        }
        gc_root(&vm.heap, mapped);
        if kind == IH_MAP {
            Value res = gen_result(vm, mapped, false);
            gc_root_reset(&vm.heap, rm);
            return res;
        }
        if kind == IH_FILTER {
            if js_truthy(mapped) {
                Value res = gen_result(vm, v, false);
                gc_root_reset(&vm.heap, rm);
                return res;
            }
            continue;
        }
        Value inner2;
        if !ih_flatten(vm, mapped, &inner2) {
            ih_finish(vm, thisv);
            ih_close(vm, src);
            gc_root_reset(&vm.heap, rm);
            return value_undefined();
        }
        ih_set(vm, thisv, "%in", inner2);
    }
    gc_root_reset(&vm.heap, rm);
    return gen_result(vm, value_undefined(), true);
}

// Abandoning a helper closes the inner iterator and the source, in that order.
private Value nat_ih_return(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    if value_is_object(thisv) {
        i32 rm = gc_root_mark(&vm.heap);
        gc_root(&vm.heap, thisv);
        Value src = ih_get(vm, thisv, "%src");
        gc_root(&vm.heap, src);
        Value inner = ih_get(vm, thisv, "%in");
        gc_root(&vm.heap, inner);
        ih_finish(vm, thisv);
        ih_close(vm, inner);
        ih_close(vm, src);
        gc_root_reset(&vm.heap, rm);
        if vm.has_pending { return value_undefined(); }
    }
    return gen_result(vm, value_undefined(), true);
}

private Value ih_method(VM* vm, Value thisv, Value* args, i32 argc, i32 kind) {
    if !ih_this(vm, thisv) { return value_undefined(); }
    Value cb = arg_at(args, argc, 0);
    if !value_is_callable(cb) {
        vm_throw_error(vm, ERR_TYPE, "argument is not a function");
        return value_undefined();
    }
    return ih_new(vm, thisv, cb, kind, 0.0);
}

// take and drop take a count: NaN or a negative one is a RangeError, and a
// fractional one truncates towards zero.
private Value ih_counted(VM* vm, Value thisv, Value* args, i32 argc, i32 kind) {
    if !ih_this(vm, thisv) { return value_undefined(); }
    f64 n = js_to_number(arg_at(args, argc, 0));
    if vm.has_pending { return value_undefined(); }
    if n != n {
        vm_throw_error(vm, ERR_RANGE, "count is not a number");
        return value_undefined();
    }
    f64 t = n < 0.0 ? 0.0 - floor(0.0 - n) : floor(n);
    if t < 0.0 {
        vm_throw_error(vm, ERR_RANGE, "count is negative");
        return value_undefined();
    }
    return ih_new(vm, thisv, value_undefined(), kind, t);
}

private Value nat_iter_map(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return ih_method(as_vm(vmp), thisv, args, argc, IH_MAP);
}
private Value nat_iter_filter(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return ih_method(as_vm(vmp), thisv, args, argc, IH_FILTER);
}
private Value nat_iter_flatmap(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return ih_method(as_vm(vmp), thisv, args, argc, IH_FLATMAP);
}
private Value nat_iter_take(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return ih_counted(as_vm(vmp), thisv, args, argc, IH_TAKE);
}
private Value nat_iter_drop(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return ih_counted(as_vm(vmp), thisv, args, argc, IH_DROP);
}

// The methods that run the iterator down: 0 reduce, 1 toArray, 2 forEach,
// 3 some, 4 every, 5 find. The three that can stop early close what is left.
private Value ih_consume(VM* vm, Value thisv, Value* args, i32 argc, i32 op) {
    if !ih_this(vm, thisv) { return value_undefined(); }
    Value cb = arg_at(args, argc, 0);
    if op != 1 && !value_is_callable(cb) {
        vm_throw_error(vm, ERR_TYPE, "argument is not a function");
        return value_undefined();
    }
    i32 rm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, thisv);
    gc_root(&vm.heap, cb);
    JsObject* arr = null;
    if op == 1 {
        arr = js_new_array(&vm.heap, vm.array_proto);
        gc_root(&vm.heap, value_cell(&arr.head));
    }
    // Two stack slots hold the accumulator and the current element. The root
    // stack would otherwise grow by one per element walked.
    i32 slot = vm.sp;
    vm_push(vm, value_undefined());
    vm_push(vm, value_undefined());
    bool have = op == 0 && argc >= 2;
    if have { *(vm.stack + slot) = *(args + 1); }
    Value res = value_undefined();
    if op == 3 { res = value_bool(false); }
    if op == 4 { res = value_bool(true); }
    f64 idx = 0.0;
    bool failed = false;
    i32 guard = 0;
    while guard < 1000000000 {
        guard++;
        Value v;
        bool done;
        if !vm_iter_next(vm, thisv, &v, &done) { failed = true; break; }
        if done { break; }
        *(vm.stack + slot + 1) = v;
        if op == 1 {
            js_array_set(arr, arr.elen, v);
            continue;
        }
        // the first element seeds reduce when no initial value was given
        if op == 0 && !have {
            *(vm.stack + slot) = v;
            have = true;
            idx = 1.0;
            continue;
        }
        Value[3] ca = { v, js_number_value(idx), value_undefined() };
        i32 n = 2;
        if op == 0 {
            ca[0] = *(vm.stack + slot);
            ca[1] = v;
            ca[2] = js_number_value(idx);
            n = 3;
        }
        Value r = vm_call_value(vm, cb, value_undefined(), &ca[0], n);
        idx = idx + 1.0;
        if vm.has_pending {
            vm.sp = slot;
            ih_close(vm, thisv);
            gc_root_reset(&vm.heap, rm);
            return value_undefined();
        }
        if op == 0 { *(vm.stack + slot) = r; }
        else if op == 3 && js_truthy(r) { res = value_bool(true); }
        else if op == 4 && !js_truthy(r) { res = value_bool(false); }
        else if op == 5 && js_truthy(r) { res = v; }
        else { continue; }
        if op >= 3 {
            vm.sp = slot;
            ih_close(vm, thisv);
            gc_root_reset(&vm.heap, rm);
            return res;
        }
    }
    if failed {
        vm.sp = slot;
        gc_root_reset(&vm.heap, rm);
        return value_undefined();
    }
    if op == 0 && !have {
        vm.sp = slot;
        gc_root_reset(&vm.heap, rm);
        vm_throw_error(vm, ERR_TYPE, "reduce of an empty iterator with no initial value");
        return value_undefined();
    }
    if op == 0 { res = *(vm.stack + slot); }
    if op == 1 { res = value_cell(&arr.head); }
    vm.sp = slot;
    gc_root_reset(&vm.heap, rm);
    return res;
}

private Value nat_iter_reduce(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return ih_consume(as_vm(vmp), thisv, args, argc, 0);
}
private Value nat_iter_toarray(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return ih_consume(as_vm(vmp), thisv, args, argc, 1);
}
private Value nat_iter_foreach(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return ih_consume(as_vm(vmp), thisv, args, argc, 2);
}
private Value nat_iter_some(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return ih_consume(as_vm(vmp), thisv, args, argc, 3);
}
private Value nat_iter_every(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return ih_consume(as_vm(vmp), thisv, args, argc, 4);
}
private Value nat_iter_find(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return ih_consume(as_vm(vmp), thisv, args, argc, 5);
}

// Iterator itself is abstract: only a subclass reaches this.
private Value nat_iterator_ctor(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    if !value_is_object(thisv) || value_as_object(thisv).proto == vm.iterator_proto {
        vm_throw_error(vm, ERR_TYPE, "Iterator is abstract, subclass it instead");
    }
    return value_undefined();
}

private bool ih_is_iterator(VM* vm, Value v) {
    JsObject* p = null;
    if value_is_generator(v) {
        p = value_as_generator(v).is_async ? vm.async_generator_proto : vm.generator_proto;
    } else if value_is_object(v) {
        p = value_as_object(v).proto;
    }
    while p != null {
        if p == vm.iterator_proto { return true; }
        p = p.proto;
    }
    return false;
}

private Value nat_iterwrap_next(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value src = value_as_native(callee).env0;
    Value m;
    if !vm_get_prop_value(vm, src, bi_atom(vm, "next"), &m) { return value_undefined(); }
    if !value_is_callable(m) {
        vm_throw_error(vm, ERR_TYPE, "iterator has no next method");
        return value_undefined();
    }
    Value dummy = value_undefined();
    return vm_call_value(vm, m, src, &dummy, 0);
}

private Value nat_iterwrap_return(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value src = value_as_native(callee).env0;
    Value m;
    if vm_get_prop_value(vm, src, bi_atom(vm, "return"), &m) && value_is_callable(m) {
        Value dummy = value_undefined();
        return vm_call_value(vm, m, src, &dummy, 0);
    }
    return gen_result(vm, value_undefined(), true);
}

// Iterator.from: an iterable or a bare iterator becomes something the helpers
// work on. One that already inherits the shared prototype is handed straight
// back; anything else is wrapped.
private Value nat_iterator_from(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value v = arg_at(args, argc, 0);
    i32 rm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, v);
    Value it;
    if value_is_string(v) {
        // a string is iterable here, unlike in flatMap
        if !vm_get_iterator(vm, v, &it) {
            gc_root_reset(&vm.heap, rm);
            return value_undefined();
        }
    } else if !value_is_reference(v) {
        gc_root_reset(&vm.heap, rm);
        vm_throw_error(vm, ERR_TYPE, "Iterator.from expects an iterator or an iterable");
        return value_undefined();
    } else {
        Value m;
        if !vm_get_prop_value(vm, v, vm_sym_iterator_id(vm), &m) {
            gc_root_reset(&vm.heap, rm);
            return value_undefined();
        }
        if value_is_callable(m) {
            Value dummy = value_undefined();
            it = vm_call_value(vm, m, v, &dummy, 0);
            if vm.has_pending {
                gc_root_reset(&vm.heap, rm);
                return value_undefined();
            }
        } else {
            it = v;
        }
    }
    gc_root(&vm.heap, it);
    if ih_is_iterator(vm, it) {
        gc_root_reset(&vm.heap, rm);
        return it;
    }
    if !value_is_object(it) {
        gc_root_reset(&vm.heap, rm);
        vm_throw_error(vm, ERR_TYPE, "Iterator.from expects an iterator or an iterable");
        return value_undefined();
    }
    JsObject* w = js_new_object(&vm.heap, vm.iterator_proto);
    Value wv = value_cell(&w.head);
    gc_root(&vm.heap, wv);
    JsNative* nx = js_new_native(&vm.heap, &nat_iterwrap_next, "next");
    gc_barrier(&nx.head, it);
    nx.env0 = it;
    props_set_desc(&w.props, bi_atom(vm, "next"), value_cell(&nx.head), METHOD_ATTRS);
    JsNative* rt = js_new_native(&vm.heap, &nat_iterwrap_return, "return");
    gc_barrier(&rt.head, it);
    rt.env0 = it;
    props_set_desc(&w.props, bi_atom(vm, "return"), value_cell(&rt.head), METHOD_ATTRS);
    gc_root_reset(&vm.heap, rm);
    return wv;
}

// `constructor` and the tag are accessors on the shared prototype, and their
// setters refuse the prototype itself: writing either through an instance
// gives that instance an own property instead.
private Value nat_iter_ctor_get(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return value_as_native(callee).env0;
}

private Value nat_iter_tag_get(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return new_str(as_vm(vmp), "Iterator");
}

private Value ih_home_set(VM* vm, Value thisv, u32 key, Value v) {
    if !value_is_object(thisv) || value_as_object(thisv) == vm.iterator_proto {
        vm_throw_error(vm, ERR_TYPE, "cannot assign to the shared iterator prototype");
        return value_undefined();
    }
    props_set_desc(&value_as_object(thisv).props, key, v, PROP_DEFAULT);
    return value_undefined();
}

private Value nat_iter_ctor_set(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    return ih_home_set(vm, thisv, bi_atom(vm, "constructor"), arg_at(args, argc, 0));
}

private Value nat_iter_tag_set(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    return ih_home_set(vm, thisv, vm_sym_to_string_tag_id(vm), arg_at(args, argc, 0));
}

// A live Map/Set iterator. It holds the collection rather than a snapshot, so
// an entry deleted before the walk reaches it is skipped, and one appended
// during the walk is still visited — the storage is append-only with a liveness
// flag per slot, which is exactly what that needs.
private Value nat_map_iter_next(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsNative* me = value_as_native(callee);
    JsMap* mp = value_as_map(me.env0);
    i32 i = map_iter_pos(mp, value_as_int(me.env1), js_to_number(me.env3));
    while i < mp.len && !*(mp.live + i) { i++; }
    JsObject* r = js_new_object(&vm.heap, vm.object_proto);
    vm_push(vm, value_cell(&r.head));
    if i >= mp.len {
        me.env1 = value_int(i);
        js_set_prop(r, vm_atom(vm, "value"), value_undefined());
        js_set_prop(r, vm_atom(vm, "done"), value_bool(true));
    } else {
        Value key = *(mp.keys + i);
        Value val = mp.is_set ? key : *(mp.vals + i);
        me.env1 = value_int(i + 1);
        me.env3 = value_number(cast(f64, *(mp.seqs + i)));
        i32 kind = value_as_int(me.env2);
        Value out = key;
        if kind == 1 { out = val; }
        else if kind == 2 {
            JsObject* pair = js_new_array(&vm.heap, vm.array_proto);
            js_array_set(pair, 0, key);
            js_array_set(pair, 1, val);
            out = value_cell(&pair.head);
        }
        js_set_prop(r, vm_atom(vm, "value"), out);
        js_set_prop(r, vm_atom(vm, "done"), value_bool(false));
    }
    vm_pop(vm);
    return value_cell(&r.head);
}

// kind: 0 keys, 1 values, 2 entries
private Value make_map_iterator(VM* vm, JsMap* mp, i32 kind) {
    i32 rm = gc_root_mark(&vm.heap);
    JsObject* it = js_new_object(&vm.heap, iter_kind_proto(vm, mp.proto == vm.set_proto ? ITER_KIND_SET : ITER_KIND_MAP));
    gc_root(&vm.heap, value_cell(&it.head));
    JsNative* nx = js_new_native(&vm.heap, &nat_map_iter_next, "next");
    gc_barrier(&nx.head, value_cell(&mp.head));
    nx.env0 = value_cell(&mp.head);
    nx.env1 = value_int(0);
    nx.env2 = value_int(kind);
    nx.env3 = value_number(-1.0);
    props_set_desc(&it.props, vm_atom(vm, "next"), value_cell(&nx.head), METHOD_ATTRS);
    gc_root_reset(&vm.heap, rm);
    return value_cell(&it.head);
}

private Value make_index_iterator(VM* vm, Value src, i32 kind) {
    return make_index_iterator_of(vm, src, kind, value_is_string(src) ? ITER_KIND_STRING : ITER_KIND_ARRAY);
}

private Value make_index_iterator_of(VM* vm, Value src, i32 kind, i32 iter_kind) {
    i32 rm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, src);
    JsObject* it = js_new_object(&vm.heap, iter_kind_proto(vm, iter_kind));
    gc_root(&vm.heap, value_cell(&it.head));
    JsNative* nx = js_new_native(&vm.heap, &nat_arr_iter_next, "next");
    gc_barrier(&nx.head, src);
    nx.env0 = src;
    nx.env1 = value_int(0);
    nx.env2 = value_int(kind);
    props_set_desc(&it.props, vm_atom(vm, "next"), value_cell(&nx.head), METHOD_ATTRS);
    gc_root_reset(&vm.heap, rm);
    return value_cell(&it.head);
}

// The kinds of built-in iterator, each with its prototype between its
// iterators and Iterator.prototype, as scripts that find Iterator.prototype
// two steps up from [].values() expect.
private {
    const i32 ITER_KIND_ARRAY = 0;
    const i32 ITER_KIND_MAP = 1;
    const i32 ITER_KIND_SET = 2;
    const i32 ITER_KIND_STRING = 3;
    const i32 ITER_KIND_REGEXP = 4;
}

private JsObject* iter_kind_proto(VM* vm, i32 k) {
    JsObject* p = vm.iter_kind_protos[k];
    return p != null ? p : vm.iterator_proto;
}

// Build the `arguments` object: an array-like plain object (Object.prototype
// proto, so not an Array and without Array methods) with own enumerable
// indices, a non-enumerable `length`, and a values iterator. Unmapped — a
// snapshot of the argument values. Installed as the VM's ArgumentsBuilder.
Value build_arguments_object(VM* vm, Value* argstart, i32 argc) {
    i32 rm = gc_root_mark(&vm.heap);
    JsObject* o = js_new_object(&vm.heap, vm.object_proto);
    gc_root(&vm.heap, value_cell(&o.head));
    for i32 i = 0; i < argc; i++ {
        js_set_prop(o, index_atom(vm, i), *(argstart + i));
    }
    props_set_desc(&o.props, vm.atom_length, value_int(argc),
        PROP_WRITABLE | PROP_CONFIGURABLE);   // length: own, non-enumerable
    // its iterator is Array.prototype.values itself, as the language has it
    props_set_desc(&o.props, vm_sym_iterator_id(vm), vm.array_values, METHOD_ATTRS);
    gc_root_reset(&vm.heap, rm);
    return value_cell(&o.head);
}

private Value nat_arr_symiter(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return make_index_iterator(as_vm(vmp), thisv, 0);
}

// The length an index iterator walks to, read the way its `next` reads it.
private i32 index_iter_len(VM* vm, Value src, bool* ok) {
    *ok = true;
    if value_is_array(src) { return value_as_object(src).elen; }
    if value_is_string(src) { return value_as_string(src).len; }
    if value_is_object(src) {
        Value lv;
        if !vm_get_prop_value(vm, src, vm.atom_length, &lv) {
            *ok = false;
            return 0;
        }
        return cast(i32, js_to_number(lv));
    }
    return 0;
}

// One step of a Map or Set iterator, in the state make_map_iterator left it.
// `entries` still builds the pair it yields, but no result object around it.
// The step of a Map or Set iterated as its own iterator (MapDirectFn).
i32 map_iter_direct(void* vmp, JsMap* mp, i32 last, Value* out) {
    VM* vm = as_vm(vmp);
    i32 i = map_iter_pos(mp, mp.hint, cast(f64, last));
    while i < mp.len && !*(mp.live + i) { i++; }
    mp.hint = i < mp.len ? i + 1 : i;
    if i >= mp.len { return 0 - 1; }
    i32 seq = cast(i32, *(mp.seqs + i));
    Value key = *(mp.keys + i);
    if mp.is_set { *out = key; return seq; }
    JsObject* pair = js_new_array(&vm.heap, vm.array_proto);
    vm_push(vm, value_cell(&pair.head));
    js_array_reserve(pair, 2);
    js_array_set(pair, 0, key);
    js_array_set(pair, 1, *(mp.vals + i));
    vm_pop(vm);
    *out = value_cell(&pair.head);
    return seq;
}

private i32 map_iter_step(VM* vm, JsNative* nx, Value* val, bool* done) {
    JsMap* mp = value_as_map(nx.env0);
    i32 i = map_iter_pos(mp, value_as_int(nx.env1), js_to_number(nx.env3));
    while i < mp.len && !*(mp.live + i) { i++; }
    if i >= mp.len {
        nx.env1 = value_int(i);
        *val = value_undefined();
        *done = true;
        return 1;
    }
    Value key = *(mp.keys + i);
    Value v = mp.is_set ? key : *(mp.vals + i);
    nx.env1 = value_int(i + 1);
    nx.env3 = value_number(cast(f64, *(mp.seqs + i)));
    *done = false;
    i32 kind = value_as_int(nx.env2);
    if kind == 0 { *val = key; return 1; }
    if kind == 1 { *val = v; return 1; }
    JsObject* pair = js_new_array(&vm.heap, vm.array_proto);
    vm_push(vm, value_cell(&pair.head));
    js_array_reserve(pair, 2);
    js_array_set(pair, 0, key);
    js_array_set(pair, 1, v);
    vm_pop(vm);
    *val = value_cell(&pair.head);
    return 1;
}

// IterFastFn: one step of an iterator whose `next` is still the native the
// built-ins installed, without the {value, done} object the protocol would
// otherwise make for each element. Anything else -- a generator, a user object,
// or one of these whose `next` has been replaced -- answers 0 and takes the
// ordinary protocol. An index iterator's `entries` builds a pair per step, so
// that kind is left to that path too.
i32 arr_iter_fast_step(void* vmp, Value iter, Value* val, bool* done) {
    VM* vm = as_vm(vmp);
    if !value_is_object(iter) { return 0; }
    JsObject* it = value_as_object(iter);
    if (it.obj_flags & (OBJF_PROXY | OBJF_ARRAY | OBJF_TYPEDARRAY)) != 0 { return 0; }
    Value* nv = props_get(&it.props, vm.atom_next);
    if nv == null || !value_is_native(*nv) { return 0; }
    JsNative* nx = value_as_native(*nv);
    if nx.fun == &nat_map_iter_next { return map_iter_step(vm, nx, val, done); }
    if nx.fun != &nat_arr_iter_next { return 0; }
    i32 kind = value_is_int(nx.env2) ? value_as_int(nx.env2) : 0;
    if kind == 2 { return 0; }
    Value src = nx.env0;
    i32 i = value_as_int(nx.env1);
    bool ok = true;
    i32 len = index_iter_len(vm, src, &ok);
    if !ok { return 0 - 1; }
    if i >= len {
        *val = value_undefined();
        *done = true;
        return 1;
    }
    *done = false;
    if kind == 1 {
        nx.env1 = value_int(i + 1);
        *val = value_int(i);
        return 1;
    }
    if value_is_array(src) {
        nx.env1 = value_int(i + 1);
        *val = js_array_get(value_as_object(src), i);
        return 1;
    }
    if value_is_string(src) {
        // a string iterates by code point, and `i` is a byte offset
        str view = gc_string_view(value_as_string(src));
        i32 n;
        ignore utf8_decode(view, i, &n);
        nx.env1 = value_int(i + n);
        str one;
        one.data = view.data + i;
        one.len = n;
        *val = new_str(vm, one);
        return 1;
    }
    // an array-like: the element is a property read, which may run user code
    Value elem;
    if !vm_get_prop_value(vm, src, index_atom(vm, i), &elem) { return 0 - 1; }
    nx.env1 = value_int(i + 1);
    *val = elem;
    return 1;
}

private Value nat_arr_values(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return make_index_iterator(as_vm(vmp), thisv, 0);
}

private Value nat_arr_keys(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return make_index_iterator(as_vm(vmp), thisv, 1);
}

private Value nat_arr_entries(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return make_index_iterator(as_vm(vmp), thisv, 2);
}

// --- generators ------------------------------------------------------------------------

private Value gen_result(VM* vm, Value val, bool done) {
    JsObject* r = js_new_object(&vm.heap, vm.object_proto);
    vm_push(vm, value_cell(&r.head));
    js_set_prop(r, vm_atom(vm, "value"), val);
    js_set_prop(r, vm_atom(vm, "done"), value_bool(done));
    return vm_pop_ret(vm, value_cell(&r.head));
}

private Value nat_gen_next(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    if !value_is_generator(thisv) {
        vm_throw_error(vm, ERR_TYPE, "next on a non-generator");
        return value_undefined();
    }
    JsGenerator* g = value_as_generator(thisv);
    if g.state == GEN_DONE {
        return gen_result(vm, value_undefined(), true);
    }
    vm_push(vm, thisv);
    Value res = vm_gen_resume(vm, g, arg_at(args, argc, 0), false);
    if vm.has_pending {
        vm_pop(vm);
        return value_undefined();
    }
    vm_push(vm, res);
    Value r = gen_result(vm, res, g.state == GEN_DONE);
    vm.sp -= 2;
    return r;
}

// Resumes a suspended generator with a return completion so its `finally`
// blocks run before it closes. A generator that has not started, or is already
// done, has nothing to unwind and just reports the value.
private Value nat_gen_return(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    if !value_is_generator(thisv) {
        return gen_result(vm, arg_at(args, argc, 0), true);
    }
    JsGenerator* g = value_as_generator(thisv);
    if g.state == GEN_DONE || g.state == GEN_START {
        g.state = GEN_DONE;
        return gen_result(vm, arg_at(args, argc, 0), true);
    }
    vm_push(vm, thisv);
    Value res = vm_gen_resume_mode(vm, g, arg_at(args, argc, 0), false, true);
    if vm.has_pending {
        vm_pop(vm);
        return value_undefined();
    }
    vm_push(vm, res);
    // a `finally` that yields leaves the generator suspended and running again
    Value r = gen_result(vm, res, g.state == GEN_DONE);
    vm.sp -= 2;
    return r;
}

private Value nat_gen_throw(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    if !value_is_generator(thisv) {
        vm_throw_error(vm, ERR_TYPE, "throw on a non-generator");
        return value_undefined();
    }
    JsGenerator* g = value_as_generator(thisv);
    if g.state == GEN_DONE || g.state == GEN_START {
        g.state = GEN_DONE;
        vm_throw(vm, arg_at(args, argc, 0));
        return value_undefined();
    }
    vm_push(vm, thisv);
    Value res = vm_gen_resume(vm, g, arg_at(args, argc, 0), true);
    if vm.has_pending {
        vm_pop(vm);
        return value_undefined();
    }
    vm_push(vm, res);
    Value r = gen_result(vm, res, g.state == GEN_DONE);
    vm.sp -= 2;
    return r;
}

private Value nat_gen_symiter(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return thisv;
}

// The async generator methods queue a request and hand back its promise.
// A rejected promise is how a misuse is reported, since these never throw.
private Value agen_call(void* vmp, Value thisv, Value* args, i32 argc, i32 kind) {
    VM* vm = as_vm(vmp);
    Value input = arg_at(args, argc, 0);
    if !value_is_generator(thisv) || !value_as_generator(thisv).is_async {
        Value p = vm_promise_new(vm);
        vm_push(vm, p);
        vm_promise_settle(vm, p, vm_make_error(vm, ERR_TYPE, "not an async generator"), true);
        return vm_pop_ret(vm, p);
    }
    return vm_agen_request(vm, thisv, input, kind);
}

private Value nat_agen_next(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return agen_call(vmp, thisv, args, argc, AG_NEXT);
}

private Value nat_agen_return(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return agen_call(vmp, thisv, args, argc, AG_RETURN);
}

private Value nat_agen_throw(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return agen_call(vmp, thisv, args, argc, AG_THROW);
}

// --- Promise -----------------------------------------------------------------------------

private Value nat_resolve_fn(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsNative* me = value_as_native(callee);
    i32 rm = gc_root_mark(&vm.heap);
    Value a = arg_at(args, argc, 0);
    gc_root(&vm.heap, a);
    vm_promise_settle(vm, me.env0, a, false);
    gc_root_reset(&vm.heap, rm);
    return value_undefined();
}

private Value nat_reject_fn(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsNative* me = value_as_native(callee);
    i32 rm = gc_root_mark(&vm.heap);
    Value a = arg_at(args, argc, 0);
    gc_root(&vm.heap, a);
    vm_promise_settle(vm, me.env0, a, true);
    gc_root_reset(&vm.heap, rm);
    return value_undefined();
}

// Promise.withResolvers: the promise plus its two settle functions, so the
// pair can be handed out without keeping them in an executor closure.
private Value nat_promise_withresolvers(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value p = vm_promise_new(vm);
    i32 rm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, p);
    JsNative* res = js_new_native(&vm.heap, &nat_resolve_fn, "resolve");
    gc_barrier(&res.head, p);
    res.env0 = p;
    gc_root(&vm.heap, value_cell(&res.head));
    JsNative* rej = js_new_native(&vm.heap, &nat_reject_fn, "reject");
    gc_barrier(&rej.head, p);
    rej.env0 = p;
    gc_root(&vm.heap, value_cell(&rej.head));
    JsObject* o = js_new_object(&vm.heap, vm.object_proto);
    gc_root(&vm.heap, value_cell(&o.head));
    js_set_prop(o, vm_atom(vm, "promise"), p);
    js_set_prop(o, vm_atom(vm, "resolve"), value_cell(&res.head));
    js_set_prop(o, vm_atom(vm, "reject"), value_cell(&rej.head));
    gc_root_reset(&vm.heap, rm);
    return value_cell(&o.head);
}

private Value nat_promise_ctor(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value executor = arg_at(args, argc, 0);
    if !value_is_callable(executor) {
        vm_throw_error(vm, ERR_TYPE, "Promise executor is not a function");
        return value_undefined();
    }
    Value p = vm_promise_new(vm);
    i32 rm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, p);
    JsNative* res = js_new_native(&vm.heap, &nat_resolve_fn, "resolve");
    gc_barrier(&res.head, p);
    res.env0 = p;
    gc_root(&vm.heap, value_cell(&res.head));
    JsNative* rej = js_new_native(&vm.heap, &nat_reject_fn, "reject");
    gc_barrier(&rej.head, p);
    rej.env0 = p;
    gc_root(&vm.heap, value_cell(&rej.head));
    Value[2] ca = { value_cell(&res.head), value_cell(&rej.head) };
    ignore vm_call_value(vm, executor, value_undefined(), &ca[0], 2);
    if vm.has_pending {
        Value e = vm.pending;
        vm.has_pending = false;
        vm.pending = value_undefined();
        gc_root(&vm.heap, e);
        vm_promise_settle(vm, p, e, true);
    }
    gc_root_reset(&vm.heap, rm);
    return p;
}

private Value nat_promise_resolve(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value v = arg_at(args, argc, 0);
    if vm_is_promise(vm, v) { return v; }
    i32 rm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, v);
    Value p = vm_promise_new(vm);
    gc_root(&vm.heap, p);
    vm_promise_settle(vm, p, v, false);
    gc_root_reset(&vm.heap, rm);
    return p;
}

private Value nat_promise_reject(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 rm = gc_root_mark(&vm.heap);
    Value v = arg_at(args, argc, 0);
    gc_root(&vm.heap, v);
    Value p = vm_promise_new(vm);
    gc_root(&vm.heap, p);
    vm_promise_settle(vm, p, v, true);
    gc_root_reset(&vm.heap, rm);
    return p;
}

private Value nat_promise_then(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    if !vm_is_promise(vm, thisv) {
        vm_throw_error(vm, ERR_TYPE, "then on a non-promise");
        return value_undefined();
    }
    return vm_promise_then(vm, thisv, arg_at(args, argc, 0), arg_at(args, argc, 1));
}

private Value nat_promise_catch(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    if !vm_is_promise(vm, thisv) {
        vm_throw_error(vm, ERR_TYPE, "catch on a non-promise");
        return value_undefined();
    }
    return vm_promise_then(vm, thisv, value_undefined(), arg_at(args, argc, 0));
}

// finally, fulfilled path: run the callback, then pass the value through.
// The value comes back wrapped in a settled promise rather than returned
// directly, because the handler is specified to await the callback's result
// before forwarding -- that is the extra tick a `finally` costs a chain.
private Value nat_finally_pass(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsNative* me = value_as_native(callee);
    if value_is_callable(me.env0) {
        Value dummy = value_undefined();
        ignore vm_call_value(vm, me.env0, value_undefined(), &dummy, 0);
        if vm.has_pending { return value_undefined(); }
    }
    Value v = arg_at(args, argc, 0);
    i32 rm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, v);
    Value p = vm_promise_new(vm);
    gc_root(&vm.heap, p);
    vm_promise_settle(vm, p, v, false);
    gc_root_reset(&vm.heap, rm);
    return p;
}

// finally, rejected path: run the callback, then re-throw. Returning the
// reason instead would make the handler a successful one and turn the
// rejection into a fulfilment, silently swallowing the error.
private Value nat_finally_throw(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsNative* me = value_as_native(callee);
    if value_is_callable(me.env0) {
        Value dummy = value_undefined();
        ignore vm_call_value(vm, me.env0, value_undefined(), &dummy, 0);
        // a throw from the callback replaces the original reason
        if vm.has_pending { return value_undefined(); }
    }
    vm_throw(vm, arg_at(args, argc, 0));
    return value_undefined();
}

private Value nat_promise_finally(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    if !vm_is_promise(vm, thisv) {
        vm_throw_error(vm, ERR_TYPE, "finally on a non-promise");
        return value_undefined();
    }
    Value cb = arg_at(args, argc, 0);
    i32 rm = gc_root_mark(&vm.heap);
    JsNative* onf = js_new_native(&vm.heap, &nat_finally_pass, "finally");
    gc_barrier(&onf.head, cb);
    onf.env0 = cb;
    gc_root(&vm.heap, value_cell(&onf.head));
    JsNative* onr = js_new_native(&vm.heap, &nat_finally_throw, "finally");
    gc_barrier(&onr.head, cb);
    onr.env0 = cb;
    gc_root(&vm.heap, value_cell(&onr.head));
    Value r = vm_promise_then(vm, thisv, value_cell(&onf.head), value_cell(&onr.head));
    gc_root_reset(&vm.heap, rm);
    return r;
}

// Promise.all: collects an array of results; rejects on the first
// rejection. Uses a shared state object counted down by element natives.
private Value nat_all_elem(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsNative* me = value_as_native(callee);
    JsObject* st = value_as_object(me.env0);   // { results, remaining, promise }
    i32 idx = value_as_int(me.env1);
    i32 rm = gc_root_mark(&vm.heap);
    Value resultsv;
    ignore js_get_prop(st, vm_atom(vm, "results"), &resultsv);
    js_array_set(value_as_object(resultsv), idx, arg_at(args, argc, 0));
    Value remv;
    ignore js_get_prop(st, vm_atom(vm, "remaining"), &remv);
    i32 rem = value_as_int(remv) - 1;
    js_set_prop(st, vm_atom(vm, "remaining"), value_int(rem));
    if rem == 0 {
        Value pv;
        ignore js_get_prop(st, vm_atom(vm, "promise"), &pv);
        gc_root(&vm.heap, pv);
        vm_promise_settle(vm, pv, resultsv, false);
    }
    gc_root_reset(&vm.heap, rm);
    return value_undefined();
}

private Value nat_all_rej(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsNative* me = value_as_native(callee);
    JsObject* st = value_as_object(me.env0);
    Value pv;
    ignore js_get_prop(st, vm_atom(vm, "promise"), &pv);
    i32 rm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, pv);
    Value a = arg_at(args, argc, 0);
    gc_root(&vm.heap, a);
    vm_promise_settle(vm, pv, a, true);
    gc_root_reset(&vm.heap, rm);
    return value_undefined();
}

// A combinator takes any iterable, not only an array. Maps, sets and
// generators are their own cell kinds, so they are drained the way Array.from
// does rather than being refused for not being arrays. Returns false (with an
// error pending) when the value cannot be iterated.
private bool combinator_list(VM* vm, Value* list, str what) {
    if value_is_array(*list) { return true; }
    if value_is_object(*list) || value_is_map(*list)
        || value_is_generator(*list) || value_is_string(*list) {
        Value[1] fa = { *list };
        Value conv = nat_array_from(cast(void*, vm), value_undefined(), value_undefined(), &fa[0], 1);
        if vm.has_pending { return false; }
        if value_is_array(conv) {
            *list = conv;
            return true;
        }
    }
    vm_throw_error(vm, ERR_TYPE, what);
    return false;
}

private Value nat_promise_all(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value list = arg_at(args, argc, 0);
    if !combinator_list(vm, &list, "Promise.all expects an iterable") {
        return value_undefined();
    }
    JsObject* items = value_as_object(list);
    i32 n = items.elen;
    i32 rm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, list);
    Value p = vm_promise_new(vm);
    gc_root(&vm.heap, p);
    JsObject* st = js_new_object(&vm.heap, null);
    gc_root(&vm.heap, value_cell(&st.head));
    JsObject* results = js_new_array(&vm.heap, vm.array_proto);
    js_array_set_length(results, n);
    js_set_prop(st, vm_atom(vm, "results"), value_cell(&results.head));
    js_set_prop(st, vm_atom(vm, "remaining"), value_int(n));
    js_set_prop(st, vm_atom(vm, "promise"), p);
    if n == 0 {
        vm_promise_settle(vm, p, value_cell(&results.head), false);
        gc_root_reset(&vm.heap, rm);
        return p;
    }
    for i32 i = 0; i < n; i++ {
        Value ev = js_array_get(items, i);
        Value evp;
        if vm_is_promise(vm, ev) {
            evp = ev;
        } else {
            evp = vm_promise_new(vm);
            vm_push(vm, evp);
            vm_promise_settle(vm, evp, ev, false);
            vm_pop(vm);
        }
        vm_push(vm, evp);
        JsNative* onf = js_new_native(&vm.heap, &nat_all_elem, "all");
        gc_barrier(&onf.head, value_cell(&st.head));
        onf.env0 = value_cell(&st.head);
        onf.env1 = value_int(i);
        vm_push(vm, value_cell(&onf.head));
        JsNative* onr = js_new_native(&vm.heap, &nat_all_rej, "all");
        gc_barrier(&onr.head, value_cell(&st.head));
        onr.env0 = value_cell(&st.head);
        Value onfv = vm_pop_ret(vm, value_cell(&onf.head));
        ignore vm_promise_then(vm, evp, onfv, value_cell(&onr.head));
        vm_pop(vm);
    }
    gc_root_reset(&vm.heap, rm);
    return p;
}

private Value nat_race_settle(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsNative* me = value_as_native(callee);
    i32 rm = gc_root_mark(&vm.heap);
    Value a = arg_at(args, argc, 0);
    gc_root(&vm.heap, a);
    vm_promise_settle(vm, me.env0, a, me.env1.bits == value_bool(true).bits);
    gc_root_reset(&vm.heap, rm);
    return value_undefined();
}

private Value nat_promise_race(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value list = arg_at(args, argc, 0);
    if !combinator_list(vm, &list, "Promise.race expects an iterable") {
        return value_undefined();
    }
    JsObject* items = value_as_object(list);
    i32 rm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, list);
    Value p = vm_promise_new(vm);
    gc_root(&vm.heap, p);
    for i32 i = 0; i < items.elen; i++ {
        Value ev = js_array_get(items, i);
        Value evp;
        if vm_is_promise(vm, ev) {
            evp = ev;
        } else {
            evp = vm_promise_new(vm);
            vm_push(vm, evp);
            vm_promise_settle(vm, evp, ev, false);
            vm_pop(vm);
        }
        vm_push(vm, evp);
        JsNative* onf = js_new_native(&vm.heap, &nat_race_settle, "race");
        gc_barrier(&onf.head, p);
        onf.env0 = p;
        gc_barrier(&onf.head, value_bool(false));
        onf.env1 = value_bool(false);
        vm_push(vm, value_cell(&onf.head));
        JsNative* onr = js_new_native(&vm.heap, &nat_race_settle, "race");
        gc_barrier(&onr.head, p);
        onr.env0 = p;
        gc_barrier(&onr.head, value_bool(true));
        onr.env1 = value_bool(true);
        Value onfv = vm_pop_ret(vm, value_cell(&onf.head));
        ignore vm_promise_then(vm, evp, onfv, value_cell(&onr.head));
        vm_pop(vm);
    }
    gc_root_reset(&vm.heap, rm);
    return p;
}

// Promise.allSettled: never rejects; each element records
// { status, value|reason } and the result fulfills when all settle.
private Value settled_record(VM* vm, Value callee, Value* args, i32 argc, bool fulfilled) {
    JsNative* me = value_as_native(callee);
    JsObject* st = value_as_object(me.env0);
    i32 idx = value_as_int(me.env1);
    i32 rm = gc_root_mark(&vm.heap);
    JsObject* rec = js_new_object(&vm.heap, vm.object_proto);
    gc_root(&vm.heap, value_cell(&rec.head));
    if fulfilled {
        js_set_prop(rec, vm_atom(vm, "status"), new_str(vm, "fulfilled"));
        js_set_prop(rec, vm_atom(vm, "value"), arg_at(args, argc, 0));
    } else {
        js_set_prop(rec, vm_atom(vm, "status"), new_str(vm, "rejected"));
        js_set_prop(rec, vm_atom(vm, "reason"), arg_at(args, argc, 0));
    }
    Value resultsv;
    ignore js_get_prop(st, vm_atom(vm, "results"), &resultsv);
    js_array_set(value_as_object(resultsv), idx, value_cell(&rec.head));
    Value remv;
    ignore js_get_prop(st, vm_atom(vm, "remaining"), &remv);
    i32 rem = value_as_int(remv) - 1;
    js_set_prop(st, vm_atom(vm, "remaining"), value_int(rem));
    if rem == 0 {
        Value pv;
        ignore js_get_prop(st, vm_atom(vm, "promise"), &pv);
        gc_root(&vm.heap, pv);
        vm_promise_settle(vm, pv, resultsv, false);
    }
    gc_root_reset(&vm.heap, rm);
    return value_undefined();
}
private Value nat_settled_ful(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return settled_record(as_vm(vmp), callee, args, argc, true);
}
private Value nat_settled_rej(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return settled_record(as_vm(vmp), callee, args, argc, false);
}

// Rejects a Promise.any with an AggregateError over the collected reasons.
private void any_reject_all(VM* vm, Value pv, Value errsv) {
    i32 rm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, pv);
    gc_root(&vm.heap, errsv);
    JsObject* agg = js_new_object(&vm.heap, vm.error_protos[ERR_AGGREGATE]);
    gc_root(&vm.heap, value_cell(&agg.head));
    props_set_desc(&agg.props, vm.atom_message, new_str(vm, "All promises were rejected"),
        PROP_WRITABLE | PROP_CONFIGURABLE);
    props_set_desc(&agg.props, vm_atom(vm, "errors"), errsv,
        PROP_WRITABLE | PROP_CONFIGURABLE);
    vm_promise_settle(vm, pv, value_cell(&agg.head), true);
    gc_root_reset(&vm.heap, rm);
}

private Value nat_any_ful(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsNative* me = value_as_native(callee);
    JsObject* st = value_as_object(me.env0);
    Value pv;
    ignore js_get_prop(st, vm_atom(vm, "promise"), &pv);
    i32 rm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, pv);
    Value a = arg_at(args, argc, 0);
    gc_root(&vm.heap, a);
    vm_promise_settle(vm, pv, a, false);   // first fulfillment wins (idempotent)
    gc_root_reset(&vm.heap, rm);
    return value_undefined();
}
private Value nat_any_rej(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsNative* me = value_as_native(callee);
    JsObject* st = value_as_object(me.env0);
    i32 idx = value_as_int(me.env1);
    i32 rm = gc_root_mark(&vm.heap);
    Value errsv;
    ignore js_get_prop(st, vm_atom(vm, "results"), &errsv);
    js_array_set(value_as_object(errsv), idx, arg_at(args, argc, 0));
    Value remv;
    ignore js_get_prop(st, vm_atom(vm, "remaining"), &remv);
    i32 rem = value_as_int(remv) - 1;
    js_set_prop(st, vm_atom(vm, "remaining"), value_int(rem));
    if rem == 0 {
        Value pv;
        ignore js_get_prop(st, vm_atom(vm, "promise"), &pv);
        any_reject_all(vm, pv, errsv);
    }
    gc_root_reset(&vm.heap, rm);
    return value_undefined();
}

// Shared setup for allSettled/any: a state object over an array input,
// wiring each element's promise to the given fulfill/reject natives.
// `any` inverts the empty/settle semantics via `is_any`.
private Value promise_combine(VM* vm, Value list, NativeFn onful, NativeFn onrej, bool is_any) {
    // any iterable is accepted, not just an array — a set or generator is its
    // own cell kind, so it is drained through the same conversion Array.from uses
    Value listv = list;
    if !combinator_list(vm, &listv, "Promise combinator expects an iterable") {
        return value_undefined();
    }
    JsObject* items = value_as_object(listv);
    i32 n = items.elen;
    i32 rm = gc_root_mark(&vm.heap);
    // a converted list is only reachable from here, so it is rooted for the run
    gc_root(&vm.heap, listv);
    Value p = vm_promise_new(vm);
    gc_root(&vm.heap, p);
    JsObject* st = js_new_object(&vm.heap, null);
    gc_root(&vm.heap, value_cell(&st.head));
    JsObject* results = js_new_array(&vm.heap, vm.array_proto);
    js_array_set_length(results, n);
    js_set_prop(st, vm_atom(vm, "results"), value_cell(&results.head));
    js_set_prop(st, vm_atom(vm, "remaining"), value_int(n));
    js_set_prop(st, vm_atom(vm, "promise"), p);
    if n == 0 {
        if is_any { any_reject_all(vm, p, value_cell(&results.head)); }
        else { vm_promise_settle(vm, p, value_cell(&results.head), false); }
        gc_root_reset(&vm.heap, rm);
        return p;
    }
    for i32 i = 0; i < n; i++ {
        Value ev = js_array_get(items, i);
        Value evp;
        if vm_is_promise(vm, ev) {
            evp = ev;
        } else {
            evp = vm_promise_new(vm);
            vm_push(vm, evp);
            vm_promise_settle(vm, evp, ev, false);
            vm_pop(vm);
        }
        vm_push(vm, evp);
        JsNative* onf = js_new_native(&vm.heap, onful, "combine");
        gc_barrier(&onf.head, value_cell(&st.head));
        onf.env0 = value_cell(&st.head);
        onf.env1 = value_int(i);
        vm_push(vm, value_cell(&onf.head));
        JsNative* onr = js_new_native(&vm.heap, onrej, "combine");
        gc_barrier(&onr.head, value_cell(&st.head));
        onr.env0 = value_cell(&st.head);
        onr.env1 = value_int(i);
        Value onfv = vm_pop_ret(vm, value_cell(&onf.head));
        ignore vm_promise_then(vm, evp, onfv, value_cell(&onr.head));
        vm_pop(vm);
    }
    gc_root_reset(&vm.heap, rm);
    return p;
}

private Value nat_promise_allsettled(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return promise_combine(as_vm(vmp), arg_at(args, argc, 0), &nat_settled_ful, &nat_settled_rej, false);
}
private Value nat_promise_any(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return promise_combine(as_vm(vmp), arg_at(args, argc, 0), &nat_any_ful, &nat_any_rej, true);
}

// --- timers ------------------------------------------------------------------------------

// Arguments after the delay are handed to the callback when it runs, so they
// are collected into an array the timer owns.
private Value timer_extra_args(VM* vm, Value* args, i32 argc) {
    if argc <= 2 { return value_undefined(); }
    JsObject* a = js_new_array(&vm.heap, vm.array_proto);
    for i32 i = 2; i < argc; i++ { js_array_set(a, i - 2, *(args + i)); }
    return value_cell(&a.head);
}

// The handle setTimeout and setInterval hand back. Node returns an object,
// and server code calls unref() on it, so a bare id throws there. valueOf
// keeps clearTimeout(id) working on either shape.
private i32 timeout_id(VM* vm, Value thisv) {
    if !value_is_object(thisv) { return 0; }
    Value* p = props_get(&value_as_object(thisv).props, bi_atom(vm, "%tid"));
    return p == null ? 0 : value_as_int(*p);
}

private Value nat_timeout_unref(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    ignore vm_timer_set_ref(vm, timeout_id(vm, thisv), false);
    return thisv;
}

private Value nat_timeout_ref(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    ignore vm_timer_set_ref(vm, timeout_id(vm, thisv), true);
    return thisv;
}

private Value nat_timeout_hasref(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    return value_bool(vm_timer_has_ref(vm, timeout_id(vm, thisv)));
}

private Value nat_timeout_refresh(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    vm_timer_refresh(vm, timeout_id(vm, thisv));
    return thisv;
}

private Value nat_timeout_valueof(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    return value_int(timeout_id(vm, thisv));
}

private Value timeout_new(VM* vm, i32 id) {
    JsObject* o = js_new_object(&vm.heap, vm.timeout_proto);
    vm_push(vm, value_cell(&o.head));
    props_set_desc(&o.props, bi_atom(vm, "%tid"), value_int(id), 0);
    return vm_pop_ret(vm, value_cell(&o.head));
}

private Value timer_add(VM* vm, Value* args, i32 argc, bool repeating) {
    Value cbfn = arg_at(args, argc, 0);
    if !value_is_callable(cbfn) {
        vm_throw_error(vm, ERR_TYPE, "callback must be a function");
        return value_undefined();
    }
    f64 delay = argc > 1 ? js_to_number(*(args + 1)) : 0.0;
    // a delay below 1ms is clamped up, so a 0ms and a 1ms timer share a
    // deadline and fire in registration order
    if delay != delay || delay < 1.0 { delay = 1.0; }
    i32 rm = gc_root_mark(&vm.heap);
    Value extra = timer_extra_args(vm, args, argc);
    gc_root(&vm.heap, extra);
    i32 id = vm_add_timer_full(vm, cbfn, delay, repeating ? delay : 0.0, extra);
    gc_root_reset(&vm.heap, rm);
    return timeout_new(vm, id);
}

private Value nat_set_timeout(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return timer_add(as_vm(vmp), args, argc, false);
}

// setInterval keeps firing until cleared. It is emphatically not setTimeout:
// a poller or heartbeat written against it would otherwise run once and stop,
// with nothing to show that it had.
private Value nat_set_interval(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return timer_add(as_vm(vmp), args, argc, true);
}

// setImmediate: due as soon as the loop next looks, so it runs after the
// current turn and any microtasks, but ahead of a timer with a real delay.
private Value nat_set_immediate(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value cbfn = arg_at(args, argc, 0);
    if !value_is_callable(cbfn) {
        vm_throw_error(vm, ERR_TYPE, "callback must be a function");
        return value_undefined();
    }
    i32 rm = gc_root_mark(&vm.heap);
    // the argument list starts one earlier than a timer's, so it is rebuilt
    JsObject* a = js_new_array(&vm.heap, vm.array_proto);
    Value extra = value_undefined();
    if argc > 1 {
        for i32 i = 1; i < argc; i++ { js_array_set(a, i - 1, *(args + i)); }
        extra = value_cell(&a.head);
    }
    gc_root(&vm.heap, extra);
    i32 id = vm_add_timer_full(vm, cbfn, 0.0, 0.0, extra);
    gc_root_reset(&vm.heap, rm);
    return timeout_new(vm, id);
}

// Takes either the Timeout object or a bare id. ToNumber cannot reach the
// object's valueOf from here, so the id is read straight off it.
private Value nat_clear_timeout(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value a0 = arg_at(args, argc, 0);
    i32 id = value_is_object(a0) ? timeout_id(vm, a0) : to_int_arg(a0);
    vm_clear_timer(vm, id);
    return value_undefined();
}

private Value nat_queue_microtask(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value cbfn = arg_at(args, argc, 0);
    if !value_is_callable(cbfn) {
        vm_throw_error(vm, ERR_TYPE, "callback must be a function");
        return value_undefined();
    }
    if value_is_callable(cbfn) {
        // schedule via an already-resolved promise reaction
        i32 rm = gc_root_mark(&vm.heap);
        Value p = vm_promise_new(vm);
        gc_root(&vm.heap, p);
        vm_promise_settle(vm, p, value_undefined(), false);
        ignore vm_promise_then(vm, p, cbfn, value_undefined());
        gc_root_reset(&vm.heap, rm);
    }
    return value_undefined();
}

// --- Map and Set ------------------------------------------------------------------

// Below this many entries a scan is cheaper than a hash, and most collections
// never grow past it.
const i32 MAP_INDEX_MIN = 8;

// The hash of a Map or Set key. Keys the same under SameValueZero must hash
// alike: a number by its value, so 5 and 5.0 meet, -0 meets +0 and NaN meets
// NaN; a string and a BigInt by their contents; anything else by identity,
// which is its bits.
private u32 map_hash(Value key) {
    if value_is_string(key) {
        return map_hash_str(gc_string_view(value_as_string(key)));
    }
    if value_is_number(key) {
        f64 d = js_to_number(key);
        if d != d { return 0x7FF80000; }
        if d == 0.0 { d = 0.0; }        // -0 hashes with +0
        // a double is stored as its own bits, so this is the number itself
        u64 b = value_number(d).bits;
        return map_hash_u32(cast(u32, b & 0xFFFFFFFF))
             ^ map_hash_u32(cast(u32, b >> 32));
    }
    if value_is_bigint(key) {
        BigNum n = bigint_view(value_as_bigint(key));
        u32 h = n.neg ? cast(u32, 0x9E3779B9) : cast(u32, 0x85EBCA6B);
        for i32 i = 0; i < n.n; i++ {
            h = h ^ map_hash_u32(cast(u32, *(n.limbs + i)));
            h = h * 0x01000193;
        }
        return h;
    }
    return map_hash_u32(cast(u32, key.bits & 0xFFFFFFFF))
         ^ map_hash_u32(cast(u32, key.bits >> 32));
}

// Records one entry at the first free slot on its probe path.
private void map_index_put(JsMap* mp, Value key, i32 at) {
    u32 mask = cast(u32, mp.icap - 1);
    u32 i = map_hash(key) & mask;
    while *(mp.index + cast(i32, i)) >= 0 { i = (i + 1) & mask; }
    *(mp.index + cast(i32, i)) = at;
}

// Builds the index over every entry, sized to stay under half full so a probe
// for a key that is not there always reaches an empty slot.
private void map_reindex(JsMap* mp) {
    i32 want = 16;
    while want < mp.len * 2 { want = want + want; }
    if mp.index == null || mp.icap != want {
        if mp.index != null { free(mp.index); }
        mp.index = alloc<i32>(want);
        mp.icap = want;
    }
    for i32 i = 0; i < want; i++ { *(mp.index + i) = 0 - 1; }
    for i32 i = 0; i < mp.len; i++ {
        if *(mp.live + i) { map_index_put(mp, *(mp.keys + i), i); }
    }
}

// Finds the live slot index of key, or -1. A deleted entry keeps its place on
// the probe path and answers for nothing, so the walk continues past it -- and
// past a stale one a weak collection's sweep left behind.
private i32 map_find(JsMap* mp, Value key) {
    if mp.index == null {
        for i32 i = 0; i < mp.len; i++ {
            if *(mp.live + i) && js_same_value_zero(*(mp.keys + i), key) { return i; }
        }
        return 0 - 1;
    }
    u32 mask = cast(u32, mp.icap - 1);
    u32 i = map_hash(key) & mask;
    while true {
        i32 at = *(mp.index + cast(i32, i));
        if at < 0 { return 0 - 1; }
        if *(mp.live + at) && js_same_value_zero(*(mp.keys + at), key) { return at; }
        i = (i + 1) & mask;
    }
    return 0 - 1;
}

private void map_put(JsMap* mp, Value key, Value val) {
    // -0 is stored as +0, so a key read back out is never negative zero;
    // lookup already treats the two as the same (SameValueZero)
    if value_is_double(key) && value_as_f64(key) == 0.0 { key = value_number(0.0); }
    i32 at = map_find(mp, key);
    gc_barrier(&mp.head, val);
    if at >= 0 {
        *(mp.vals + at) = val;
        return;
    }
    gc_barrier(&mp.head, key);
    map_reserve(mp);
    *(mp.keys + mp.len) = key;
    *(mp.vals + mp.len) = val;
    *(mp.live + mp.len) = true;
    *(mp.seqs + mp.len) = mp.next_seq;
    mp.next_seq++;
    i32 slot = mp.len;
    mp.len++;
    mp.count++;
    if mp.index == null {
        // the index starts paying for itself here
        if mp.len >= MAP_INDEX_MIN { map_reindex(mp); }
        return;
    }
    if mp.len * 2 >= mp.icap { map_reindex(mp); return; }
    map_index_put(mp, key, slot);
}

// Drops the tombstones once they are three quarters of the slots and at
// least 16, unless a native walk over the slots is under way: the storage
// stays within four times what is live, and a compaction, which rebuilds
// the index, comes once per three deletes a live entry. Live entries keep
// their order and their numbers.
private void map_maybe_compact(JsMap* mp) {
    i32 dead = mp.len - mp.count;
    if mp.pinned != 0 || dead < 16 || dead < 3 * mp.count { return; }
    i32 j = 0;
    for i32 i = 0; i < mp.len; i++ {
        if !*(mp.live + i) { continue; }
        *(mp.keys + j) = *(mp.keys + i);
        *(mp.vals + j) = *(mp.vals + i);
        *(mp.seqs + j) = *(mp.seqs + i);
        *(mp.live + j) = true;
        j++;
    }
    mp.len = j;
    // the index keeps its size, which the slots grow back into
    if mp.index != null {
        for i32 i = 0; i < mp.icap; i++ { *(mp.index + i) = 0 - 1; }
        for i32 i = 0; i < mp.len; i++ { map_index_put(mp, *(mp.keys + i), i); }
    }
}

// Where an iterator that stopped before slot `p`, having returned the entry
// numbered `last` (-1 for none), goes on: at p if the slot before it still
// holds that entry, else, the slots having moved, at the first entry
// numbered after it.
private i32 map_iter_pos(JsMap* mp, i32 p, f64 last) {
    if p == 0 && last < 0.0 { return 0; }
    if p > 0 && p - 1 < mp.len && cast(f64, *(mp.seqs + p - 1)) == last { return p; }
    i32 lo = 0;
    i32 hi = mp.len;
    while lo < hi {
        i32 mid = lo + (hi - lo) / 2;
        if cast(f64, *(mp.seqs + mid)) <= last { lo = mid + 1; } else { hi = mid; }
    }
    return lo;
}

// The collection's storage. A `class X extends Set` instance is an ordinary
// object that carries the storage under a hidden property instead of being a
// JsMap: a JsMap has no property table, so the instance must stay an object
// for fields assigned in the subclass to survive.
private JsMap* map_storage(VM* vm, Value thisv) {
    if value_is_map(thisv) { return value_as_map(thisv); }
    if value_is_object(thisv) {
        Value* d = props_get(&value_as_object(thisv).props, bi_atom(vm, "%mapdata"));
        if d != null && value_is_map(*d) { return value_as_map(*d); }
    }
    return null;
}

private JsMap* this_map(VM* vm, Value thisv) {
    JsMap* mp = map_storage(vm, thisv);
    if mp != null { return mp; }
    vm_throw_error(vm, ERR_TYPE, "receiver is not a Map or Set");
    return null;
}

private Value make_map(VM* vm, Value thisv, Value iterable, bool is_set) {
    // a plain call arrives with no receiver; `new` always builds one first
    if !value_is_object(thisv) {
        vm_throw_error(vm, ERR_TYPE, is_set ? "Constructor Set requires 'new'"
                                            : "Constructor Map requires 'new'");
        return value_undefined();
    }
    JsObject* base = is_set ? vm_set_proto(vm) : vm_map_proto(vm);
    JsMap* mp = js_new_map(&vm.heap, base, is_set);
    // `new Subclass(...)` arrives with a receiver already built from the
    // subclass prototype; hand it the storage and keep that object. A direct
    // `new Set()` (receiver prototype is the built-in one) yields the JsMap
    // itself, which the caller substitutes for the receiver.
    JsObject* recv = null;
    if value_is_object(thisv) && value_as_object(thisv).proto != base {
        recv = value_as_object(thisv);
        props_set_desc(&recv.props, bi_atom(vm, "%mapdata"), value_cell(&mp.head), 0);
    }
    Value result = recv != null ? value_cell(&recv.head) : value_cell(&mp.head);
    if bi_nullish(iterable) { return result; }
    i32 rm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, value_cell(&mp.head));
    if value_is_array(iterable) {
        JsObject* a = value_as_object(iterable);
        for i32 i = 0; i < a.elen; i++ {
            Value e = js_array_get(a, i);
            if is_set {
                map_put(mp, e, value_undefined());
            } else if value_is_array(e) {
                JsObject* pair = value_as_object(e);
                map_put(mp, js_array_get(pair, 0), js_array_get(pair, 1));
            } else {
                // a Map entry has to be an object to read [0] and [1] from
                gc_root_reset(&vm.heap, rm);
                vm_throw_error(vm, ERR_TYPE, "iterator value is not an entry object");
                return value_undefined();
            }
        }
    } else {
        // general iterables: strings, other Sets/Maps, generators
        Value it;
        if vm_get_iterator(vm, iterable, &it) {
            gc_root(&vm.heap, it);
            while true {
                Value e;
                bool done;
                if !vm_iter_next(vm, it, &e, &done) { break; }
                if done { break; }
                gc_root(&vm.heap, e);
                if is_set {
                    map_put(mp, e, value_undefined());
                } else if value_is_array(e) {
                    JsObject* pair = value_as_object(e);
                    map_put(mp, js_array_get(pair, 0), js_array_get(pair, 1));
                } else {
                    vm_throw_error(vm, ERR_TYPE, "iterator value is not an entry object");
                    break;
                }
            }
        }
        if vm.has_pending {
            gc_root_reset(&vm.heap, rm);
            return value_undefined();
        }
    }
    gc_root_reset(&vm.heap, rm);
    return result;
}

private Value nat_map_ctor(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return make_map(as_vm(vmp), thisv, arg_at(args, argc, 0), false);
}

private Value nat_set_ctor(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return make_map(as_vm(vmp), thisv, arg_at(args, argc, 0), true);
}

private Value nat_map_set(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsMap* mp = this_map(vm, thisv);
    if mp == null { return value_undefined(); }
    map_put(mp, arg_at(args, argc, 0), arg_at(args, argc, 1));
    return thisv;
}

private Value nat_set_add(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsMap* mp = this_map(vm, thisv);
    if mp == null { return value_undefined(); }
    map_put(mp, arg_at(args, argc, 0), value_undefined());
    return thisv;
}

// --- set operations ---------------------------------------------------------
//
// The argument is a "set-like": anything with a numeric size, a has() and a
// keys(). A Set qualifies, and so does a Map, by its keys. An array does
// not, which is a TypeError rather than a silent walk of its indices.

private struct SetLike {
    Value obj;
    Value has;
    Value keys;
    f64 size;
    bool ok;
}

private SetLike setlike_of(VM* vm, Value v) {
    SetLike r;
    r.obj = v;
    r.has = value_undefined();
    r.keys = value_undefined();
    r.size = 0.0;
    r.ok = false;
    if !value_is_object(v) && !value_is_map(v) {
        vm_throw_error(vm, ERR_TYPE, "argument is not set-like");
        return r;
    }
    Value sz;
    if !vm_get_prop_value(vm, v, bi_atom(vm, "size"), &sz) || vm.has_pending {
        if !vm.has_pending { vm_throw_error(vm, ERR_TYPE, "argument has no size"); }
        return r;
    }
    f64 n = js_to_number(sz);
    if n != n {
        vm_throw_error(vm, ERR_TYPE, "argument has no size");
        return r;
    }
    Value hasf;
    Value keysf;
    if !vm_get_prop_value(vm, v, bi_atom(vm, "has"), &hasf) || !value_is_callable(hasf) {
        vm_throw_error(vm, ERR_TYPE, "argument has no has()");
        return r;
    }
    if !vm_get_prop_value(vm, v, bi_atom(vm, "keys"), &keysf) || !value_is_callable(keysf) {
        vm_throw_error(vm, ERR_TYPE, "argument has no keys()");
        return r;
    }
    r.has = hasf;
    r.keys = keysf;
    r.size = n;
    r.ok = true;
    return r;
}

private bool setlike_has(VM* vm, SetLike* o, Value v) {
    Value one = v;
    Value r = vm_call_value(vm, o.has, o.obj, &one, 1);
    if vm.has_pending { return false; }
    return js_truthy(r);
}

// The other side's elements, in its own order. Read through keys() so a Map
// contributes its keys and a custom set-like is honoured.
private JsObject* setlike_keys(VM* vm, SetLike* o) {
    JsObject* out = js_new_array(&vm.heap, vm.array_proto);
    vm_push(vm, value_cell(&out.head));
    Value it = vm_call_value(vm, o.keys, o.obj, null, 0);
    if vm.has_pending { vm.sp--; return out; }
    vm_push(vm, it);
    Value nextf;
    if vm_get_prop_value(vm, it, bi_atom(vm, "next"), &nextf) && value_is_callable(nextf) {
        i32 guard = 0;
        while guard < 100000000 {
            guard++;
            Value step = vm_call_value(vm, nextf, it, null, 0);
            if vm.has_pending { break; }
            vm_push(vm, step);
            Value done;
            bool fin = vm_get_prop_value(vm, step, bi_atom(vm, "done"), &done) && js_truthy(done);
            Value val;
            bool got = vm_get_prop_value(vm, step, bi_atom(vm, "value"), &val);
            vm.sp--;
            if fin { break; }
            if got { js_array_set(out, out.elen, val); }
        }
    }
    vm.sp--;
    vm.sp--;
    return out;
}

private JsMap* new_set(VM* vm) {
    return js_new_map(&vm.heap, vm.set_proto, true);
}

// 0 union, 1 intersection, 2 difference, 3 symmetric difference
private Value set_combine(void* vmp, Value thisv, Value* args, i32 argc, i32 op) {
    VM* vm = as_vm(vmp);
    JsMap* mp = this_map(vm, thisv);
    if mp == null { return value_undefined(); }
    i32 rm = gc_root_mark(&vm.heap);
    SetLike other = setlike_of(vm, arg_at(args, argc, 0));
    if !other.ok {
        gc_root_reset(&vm.heap, rm);
        return value_undefined();
    }
    gc_root(&vm.heap, other.obj);
    JsMap* out = new_set(vm);
    gc_root(&vm.heap, value_cell(&out.head));
    // Intersection walks whichever side is smaller, and the result keeps
    // that side's order, which is what node does.
    bool other_first = op == 1 && other.size < cast(f64, mp.count);
    if !other_first {
        mp.pinned++;
        for i32 i = 0; i < mp.len; i++ {
            if !*(mp.live + i) { continue; }
            Value k = *(mp.keys + i);
            bool inb = setlike_has(vm, &other, k);
            if vm.has_pending { mp.pinned--; gc_root_reset(&vm.heap, rm); return value_undefined(); }
            bool keep = op == 0 || (op == 1 && inb) || (op >= 2 && !inb);
            if keep { map_put(out, k, value_undefined()); }
        }
        mp.pinned--;
    }
    if op != 2 {
        JsObject* ks = setlike_keys(vm, &other);
        gc_root(&vm.heap, value_cell(&ks.head));
        if vm.has_pending { gc_root_reset(&vm.heap, rm); return value_undefined(); }
        for i32 i = 0; i < ks.elen; i++ {
            Value k = js_array_get(ks, i);
            bool mine = map_find(mp, k) >= 0;
            bool keep = op == 0 || (op == 1 && other_first && mine) || (op == 3 && !mine);
            if keep { map_put(out, k, value_undefined()); }
        }
    }
    Value r = value_cell(&out.head);
    gc_root_reset(&vm.heap, rm);
    return r;
}

private Value nat_set_union(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return set_combine(vmp, thisv, args, argc, 0);
}
private Value nat_set_intersection(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return set_combine(vmp, thisv, args, argc, 1);
}
private Value nat_set_difference(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return set_combine(vmp, thisv, args, argc, 2);
}
private Value nat_set_symdifference(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return set_combine(vmp, thisv, args, argc, 3);
}

// 0 subset, 1 superset, 2 disjoint
private Value set_relate(void* vmp, Value thisv, Value* args, i32 argc, i32 op) {
    VM* vm = as_vm(vmp);
    JsMap* mp = this_map(vm, thisv);
    if mp == null { return value_undefined(); }
    i32 rm = gc_root_mark(&vm.heap);
    SetLike other = setlike_of(vm, arg_at(args, argc, 0));
    if !other.ok {
        gc_root_reset(&vm.heap, rm);
        return value_undefined();
    }
    gc_root(&vm.heap, other.obj);
    bool result = true;
    if op == 1 {
        // every element of the other side has to be here
        JsObject* ks = setlike_keys(vm, &other);
        gc_root(&vm.heap, value_cell(&ks.head));
        if vm.has_pending { gc_root_reset(&vm.heap, rm); return value_undefined(); }
        for i32 i = 0; i < ks.elen; i++ {
            if map_find(mp, js_array_get(ks, i)) < 0 { result = false; }
        }
    } else {
        if op == 0 && cast(f64, mp.count) > other.size { result = false; }
        else {
            mp.pinned++;
            for i32 i = 0; i < mp.len; i++ {
                if !*(mp.live + i) { continue; }
                bool inb = setlike_has(vm, &other, *(mp.keys + i));
                if vm.has_pending { mp.pinned--; gc_root_reset(&vm.heap, rm); return value_undefined(); }
                if op == 0 && !inb { result = false; }
                if op == 2 && inb { result = false; }
            }
            mp.pinned--;
        }
    }
    gc_root_reset(&vm.heap, rm);
    return value_bool(result);
}

private Value nat_set_is_subset(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return set_relate(vmp, thisv, args, argc, 0);
}
private Value nat_set_is_superset(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return set_relate(vmp, thisv, args, argc, 1);
}
private Value nat_set_is_disjoint(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return set_relate(vmp, thisv, args, argc, 2);
}

// --- base64 globals, buffer validators, crc32, util helpers ----------------

// The web codecs report a DOMException named InvalidCharacterError. tsmc has
// no DOMException, so this is an Error wearing the name callers check.
private void throw_named(VM* vm, str name, str msg) {
    i32 rm = gc_root_mark(&vm.heap);
    Value e = vm_make_error(vm, ERR_TYPE, msg);
    gc_root(&vm.heap, e);
    if value_is_object(e) {
        props_set_desc(&value_as_object(e).props, bi_atom(vm, "name"), new_str(vm, name), PROP_DEFAULT);
    }
    vm_throw(vm, e);
    gc_root_reset(&vm.heap, rm);
}

// btoa takes a string of code units that each fit in a byte. Anything above
// that has no single-byte form, which is the error rather than a silent
// truncation.
private Value nat_btoa(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 rm = gc_root_mark(&vm.heap);
    Value sv = js_to_string_value(vm, arg_at(args, argc, 0));
    gc_root(&vm.heap, sv);
    str src = sview(sv);
    str_buf raw;
    str_buf_init(&raw);
    i32 i = 0;
    while i < src.len {
        i32 c = cast(i32, *(src.data + i));
        i32 cp = c;
        i32 adv = 1;
        if c >= 0xF0 { cp = 0x10000; adv = 4; }
        else if c >= 0xE0 { cp = 0x1000; adv = 3; }
        else if c >= 0xC0 {
            cp = ((c & 0x1F) << 6) | (i + 1 < src.len ? (cast(i32, *(src.data + i + 1)) & 0x3F) : 0);
            adv = 2;
        }
        if cp > 0xFF {
            str_buf_free(&raw);
            gc_root_reset(&vm.heap, rm);
            throw_named(vm, "InvalidCharacterError", "string contains a character outside latin1");
            return value_undefined();
        }
        str_buf_add_byte(&raw, cast(u8, cp));
        i += adv;
    }
    str_buf out;
    str_buf_init(&out);
    b64_encode(&out, raw.data, raw.len, false);
    str_buf_free(&raw);
    Value r = new_str(vm, str_buf_to_str(&out));
    str_buf_free(&out);
    gc_root_reset(&vm.heap, rm);
    return r;
}

private bool b64_is_valid(str s) {
    i32 seen = 0;
    i32 pad = 0;
    for i32 i = 0; i < s.len; i++ {
        u8 c = *(s.data + i);
        if c == ' ' || c == '\t' || c == '\n' || c == '\r' { continue; }
        if c == '=' { pad++; continue; }
        if pad > 0 { return false; }
        if b64_val(c) < 0 { return false; }
        seen++;
    }
    if pad > 2 { return false; }
    return seen % 4 != 1;
}

private Value nat_atob(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 rm = gc_root_mark(&vm.heap);
    Value sv = js_to_string_value(vm, arg_at(args, argc, 0));
    gc_root(&vm.heap, sv);
    str src = sview(sv);
    if !b64_is_valid(src) {
        gc_root_reset(&vm.heap, rm);
        throw_named(vm, "InvalidCharacterError", "string is not valid base64");
        return value_undefined();
    }
    str_buf raw;
    str_buf_init(&raw);
    b64_decode(&raw, src);
    Value tmp = buf_from_bytes(vm, raw.data, raw.len);
    gc_root(&vm.heap, tmp);
    str_buf_free(&raw);
    // one code unit per byte, which is latin1
    JsObject* b = value_as_object(tmp);
    Value r = bytes_to_str(vm, b, ENC_LATIN1, 0, buf_len(b));
    gc_root_reset(&vm.heap, rm);
    return r;
}

private Value nat_buffer_isutf8(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    str_buf sb;
    str_buf_init(&sb);
    if !codec_bytes(vm, arg_at(args, argc, 0), &sb) {
        str_buf_free(&sb);
        vm_throw_error(vm, ERR_TYPE, "expected a buffer, typed array or ArrayBuffer");
        return value_undefined();
    }
    bool ok = utf8_is_valid(sb.data, sb.len);
    str_buf_free(&sb);
    return value_bool(ok);
}

private Value nat_buffer_isascii(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    str_buf sb;
    str_buf_init(&sb);
    if !codec_bytes(vm, arg_at(args, argc, 0), &sb) {
        str_buf_free(&sb);
        vm_throw_error(vm, ERR_TYPE, "expected a buffer, typed array or ArrayBuffer");
        return value_undefined();
    }
    bool ok = true;
    for i32 i = 0; i < sb.len; i++ {
        if *(sb.data + i) >= 0x80 { ok = false; }
    }
    str_buf_free(&sb);
    return value_bool(ok);
}

// CRC-32, reflected, polynomial 0xEDB88320. The check value for "123456789"
// is 3421780262, which is what pins the byte order.
private Value nat_zlib_crc32(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 rm = gc_root_mark(&vm.heap);
    str_buf sb;
    str_buf_init(&sb);
    Value a0 = arg_at(args, argc, 0);
    if !codec_bytes(vm, a0, &sb) {
        Value sv = js_to_string_value(vm, a0);
        gc_root(&vm.heap, sv);
        str v = sview(sv);
        str_buf_add_bytes(&sb, v.data, v.len);
    }
    u32 crc = 0xFFFFFFFF;
    for i32 i = 0; i < sb.len; i++ {
        crc = crc ^ cast(u32, *(sb.data + i));
        for i32 k = 0; k < 8; k++ {
            u32 mask = 0 - (crc & 1);
            crc = (crc >> 1) ^ (0xEDB88320 & mask);
        }
    }
    str_buf_free(&sb);
    gc_root_reset(&vm.heap, rm);
    return value_number(cast(f64, crc ^ 0xFFFFFFFF));
}

// Drops the escape sequences a terminal would act on, keeping the text.
private Value nat_util_strip_vt(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 rm = gc_root_mark(&vm.heap);
    Value sv = js_to_string_value(vm, arg_at(args, argc, 0));
    gc_root(&vm.heap, sv);
    str src = sview(sv);
    str_buf out;
    str_buf_init(&out);
    i32 i = 0;
    while i < src.len {
        u8 c = *(src.data + i);
        if c == 0x1B && i + 1 < src.len {
            u8 n = *(src.data + i + 1);
            if n == '[' {
                i += 2;
                while i < src.len {
                    u8 f = *(src.data + i);
                    i++;
                    if f >= 0x40 && f <= 0x7E { break; }
                }
                continue;
            }
            if n == ']' {
                i += 2;
                while i < src.len {
                    if *(src.data + i) == 0x07 { i++; break; }
                    i++;
                }
                continue;
            }
            i += 2;
            continue;
        }
        str_buf_add_byte(&out, c);
        i++;
    }
    Value r = new_str(vm, str_buf_to_str(&out));
    str_buf_free(&out);
    gc_root_reset(&vm.heap, rm);
    return r;
}

private Value nat_util_tousv(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 rm = gc_root_mark(&vm.heap);
    Value sv = js_to_string_value(vm, arg_at(args, argc, 0));
    gc_root(&vm.heap, sv);
    str_buf sb;
    str_buf_init(&sb);
    wtf8_sanitize_into(&sb, sview(sv));
    Value r = new_str(vm, str_buf_to_str(&sb));
    str_buf_free(&sb);
    gc_root_reset(&vm.heap, rm);
    return r;
}

// The logger debuglog hands back. Silent unless its section was switched on,
// which is what makes it safe to call on a hot path.
private Value nat_debuglog_call(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsNative* me = value_as_native(callee);
    if !js_truthy(me.env0) { return value_undefined(); }
    i32 rm = gc_root_mark(&vm.heap);
    Value msg = nat_util_format(vmp, callee, thisv, args, argc);
    gc_root(&vm.heap, msg);
    str_buf out;
    str_buf_init(&out);
    str_buf_add(&out, sview(me.env1));
    str_buf_add(&out, sview(msg));
    Value line = new_str(vm, str_buf_to_str(&out));
    gc_root(&vm.heap, line);
    str_buf_free(&out);
    console_emit(vm, line, true);
    gc_root_reset(&vm.heap, rm);
    return value_undefined();
}

private Value nat_util_debuglog(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 rm = gc_root_mark(&vm.heap);
    Value sec = js_to_string_value(vm, arg_at(args, argc, 0));
    gc_root(&vm.heap, sec);
    bool on = false;
    Value* pv = intmap_get<Value>(&vm.globals, bi_atom(vm, "process"));
    Value envv;
    if pv != null && vm_get_prop_value(vm, *pv, bi_atom(vm, "env"), &envv) {
        Value dbg;
        if vm_get_prop_value(vm, envv, bi_atom(vm, "NODE_DEBUG"), &dbg) && value_is_string(dbg) {
            str want = sview(sec);
            str have = sview(dbg);
            on = str_contains(have, want);
        }
    }
    // node tags each line with the section and the pid, so interleaved
    // output from several sections stays readable.
    str_buf pre;
    str_buf_init(&pre);
    str sname = sview(sec);
    for i32 i = 0; i < sname.len; i++ {
        u8 c = *(sname.data + i);
        if c >= 'a' && c <= 'z' { c = cast(u8, c - 32); }
        str_buf_add_byte(&pre, c);
    }
    str_buf_add(&pre, " ");
    Value pidv = value_undefined();
    if pv != null { ignore vm_get_prop_value(vm, *pv, bi_atom(vm, "pid"), &pidv); }
    util_append_num(vm, &pre, js_to_number(pidv));
    str_buf_add(&pre, ": ");
    Value prefix = new_str(vm, str_buf_to_str(&pre));
    gc_root(&vm.heap, prefix);
    str_buf_free(&pre);
    JsNative* logfn = js_new_native(&vm.heap, &nat_debuglog_call, "debuglog");
    gc_barrier(&logfn.head, value_bool(on));
    logfn.env0 = value_bool(on);
    gc_barrier(&logfn.head, prefix);
    logfn.env1 = prefix;
    Value fv = value_cell(&logfn.head);
    gc_root(&vm.heap, fv);
    props_set_desc(&logfn.props, bi_atom(vm, "enabled"), value_bool(on), PROP_DEFAULT);
    gc_root_reset(&vm.heap, rm);
    return fv;
}

private Value nat_map_get(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsMap* mp = this_map(vm, thisv);
    if mp == null { return value_undefined(); }
    i32 at = map_find(mp, arg_at(args, argc, 0));
    if at < 0 { return value_undefined(); }
    return *(mp.vals + at);
}

private Value nat_map_has(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsMap* mp = this_map(vm, thisv);
    if mp == null { return value_undefined(); }
    return value_bool(map_find(mp, arg_at(args, argc, 0)) >= 0);
}

private Value nat_map_delete(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsMap* mp = this_map(vm, thisv);
    if mp == null { return value_undefined(); }
    i32 at = map_find(mp, arg_at(args, argc, 0));
    if at < 0 { return value_bool(false); }
    *(mp.live + at) = false;
    mp.count--;
    map_maybe_compact(mp);
    return value_bool(true);
}

// WeakMap/WeakSet: keys are held weakly and must be references (objects,
// functions, arrays). No iteration or size — keys are not observable.
private Value make_weak(VM* vm, Value iterable, bool is_set) {
    JsObject* proto = is_set ? vm_weakset_proto(vm) : vm_weakmap_proto(vm);
    JsMap* mp = js_new_map(&vm.heap, proto, is_set);
    mp.weak = true;
    vm.any_weak = true;
    vec_push(&vm.weak_maps, mp);
    if bi_nullish(iterable) { return value_cell(&mp.head); }
    i32 rm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, value_cell(&mp.head));
    Value it;
    if vm_get_iterator(vm, iterable, &it) {
        gc_root(&vm.heap, it);
        while true {
            Value e;
            bool done;
            if !vm_iter_next(vm, it, &e, &done) { break; }
            if done { break; }
            gc_root(&vm.heap, e);
            if is_set {
                if !value_is_reference(e) {
                    vm_throw_error(vm, ERR_TYPE, "Invalid value used in weak set");
                    break;
                }
                map_put(mp, e, value_undefined());
            } else if value_is_array(e) {
                JsObject* pair = value_as_object(e);
                Value k = js_array_get(pair, 0);
                if !value_is_reference(k) {
                    vm_throw_error(vm, ERR_TYPE, "Invalid value used as weak map key");
                    break;
                }
                map_put(mp, k, js_array_get(pair, 1));
            }
        }
    }
    gc_root_reset(&vm.heap, rm);
    if vm.has_pending { return value_undefined(); }
    return value_cell(&mp.head);
}

private Value nat_weakmap_ctor(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return make_weak(as_vm(vmp), arg_at(args, argc, 0), false);
}
private Value nat_weakset_ctor(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return make_weak(as_vm(vmp), arg_at(args, argc, 0), true);
}

private Value nat_weakmap_set(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsMap* mp = this_map(vm, thisv);
    if mp == null { return value_undefined(); }
    Value k = arg_at(args, argc, 0);
    if !value_is_reference(k) && !value_is_symbol(k) {
        vm_throw_error(vm, ERR_TYPE, "Invalid value used as weak map key");
        return value_undefined();
    }
    map_put(mp, k, arg_at(args, argc, 1));
    return thisv;
}
private Value nat_weakset_add(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsMap* mp = this_map(vm, thisv);
    if mp == null { return value_undefined(); }
    Value k = arg_at(args, argc, 0);
    if !value_is_reference(k) {
        vm_throw_error(vm, ERR_TYPE, "Invalid value used in weak set");
        return value_undefined();
    }
    map_put(mp, k, value_undefined());
    return thisv;
}

private Value nat_map_clear(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsMap* mp = this_map(vm, thisv);
    if mp == null { return value_undefined(); }
    mp.len = 0;
    mp.count = 0;
    // the index described entries that are gone
    if mp.index != null {
        free(mp.index);
        mp.index = null;
        mp.icap = 0;
    }
    return value_undefined();
}

private Value nat_map_size(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsMap* mp = this_map(vm, thisv);
    if mp == null { return value_int(0); }
    return value_int(mp.count);
}

private Value nat_map_foreach(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsMap* mp = this_map(vm, thisv);
    if mp == null { return value_undefined(); }
    Value fun = arg_at(args, argc, 0);
    if !value_is_callable(fun) {
        vm_throw_error(vm, ERR_TYPE, "callback is not a function");
        return value_undefined();
    }
    i32 rm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, thisv);
    mp.pinned++;
    for i32 i = 0; i < mp.len; i++ {
        if !*(mp.live + i) { continue; }
        Value key = *(mp.keys + i);
        Value val = mp.is_set ? key : *(mp.vals + i);
        Value[3] ca = { val, key, thisv };
        ignore vm_call_value(vm, fun, arg_at(args, argc, 1), &ca[0], 3);
        if vm.has_pending { break; }
    }
    mp.pinned--;
    map_maybe_compact(mp);
    gc_root_reset(&vm.heap, rm);
    return value_undefined();
}

private Value nat_map_keys(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsMap* mp = this_map(vm, thisv);
    if mp == null { return value_undefined(); }
    return make_map_iterator(vm, mp, 0);
}

private Value nat_map_values(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsMap* mp = this_map(vm, thisv);
    if mp == null { return value_undefined(); }
    return make_map_iterator(vm, mp, 1);
}

private Value nat_map_entries(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsMap* mp = this_map(vm, thisv);
    if mp == null { return value_undefined(); }
    return make_map_iterator(vm, mp, 2);
}

// --- Date -------------------------------------------------------------------------------

private f64 date_ms(VM* vm, Value thisv) {
    if !value_is_object(thisv) { return 0.0 / 0.0; }
    Value t;
    if js_get_prop(value_as_object(thisv), bi_atom(vm, "%t"), &t) {
        return js_to_number(t);
    }
    return 0.0 / 0.0;
}

private bool is_leap(i64 y) {
    return (y % 4 == 0 && y % 100 != 0) || y % 400 == 0;
}

private i32 days_in_month(i64 y, i32 m) {
    i32[12] dm = { 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    if m == 1 && is_leap(y) { return 29; }
    return dm[m];
}

struct DateParts {
    i64 year;
    i32 month;
    i32 day;
    i32 hour;
    i32 min;
    i32 sec;
    i32 ms;
    i32 wday;
}

// Decomposes a UTC millisecond timestamp.
private DateParts date_decompose(f64 t) {
    DateParts d;
    i64 ms_total = cast(i64, t);
    i64 days = ms_total / 86400000;
    i64 rem = ms_total % 86400000;
    if rem < 0 { rem += 86400000; days--; }
    d.ms = cast(i32, rem % 1000);
    rem = rem / 1000;
    d.sec = cast(i32, rem % 60);
    rem = rem / 60;
    d.min = cast(i32, rem % 60);
    d.hour = cast(i32, rem / 60);
    d.wday = cast(i32, ((days % 7) + 11) % 7);   // 1970-01-01 was Thursday(4)
    i64 y = 1970;
    while true {
        i64 dy = is_leap(y) ? 366 : 365;
        if days >= dy { days -= dy; y++; }
        else if days < 0 { y--; days += is_leap(y) ? 366 : 365; }
        else { break; }
    }
    d.year = y;
    i32 mo = 0;
    while true {
        i32 dim = days_in_month(y, mo);
        if days >= dim { days -= dim; mo++; }
        else { break; }
    }
    d.month = mo;
    d.day = cast(i32, days) + 1;
    return d;
}

private f64 date_compose(i64 y, i32 mo, i32 day, i32 hr, i32 mi, i32 se, i32 mms) {
    while mo < 0 { mo += 12; y--; }
    while mo >= 12 { mo -= 12; y++; }
    i64 days = 0;
    if y >= 1970 {
        for i64 yy = 1970; yy < y; yy++ { days += is_leap(yy) ? 366 : 365; }
    } else {
        for i64 yy = y; yy < 1970; yy++ { days -= is_leap(yy) ? 366 : 365; }
    }
    for i32 m = 0; m < mo; m++ { days += days_in_month(y, m); }
    days += day - 1;
    return cast(f64, days) * 86400000.0 + cast(f64, hr) * 3600000.0
        + cast(f64, mi) * 60000.0 + cast(f64, se) * 1000.0 + cast(f64, mms);
}

// years 0..99 map to 1900..1999 (legacy Date behavior)
private i64 date_year_expand(i64 y) {
    if y >= 0 && y <= 99 { return y + 1900; }
    return y;
}

private str wday_abbr(i32 w) {
    if w == 0 { return "Sun"; }
    if w == 1 { return "Mon"; }
    if w == 2 { return "Tue"; }
    if w == 3 { return "Wed"; }
    if w == 4 { return "Thu"; }
    if w == 5 { return "Fri"; }
    return "Sat";
}

private str month_abbr(i32 m) {
    if m == 0 { return "Jan"; }
    if m == 1 { return "Feb"; }
    if m == 2 { return "Mar"; }
    if m == 3 { return "Apr"; }
    if m == 4 { return "May"; }
    if m == 5 { return "Jun"; }
    if m == 6 { return "Jul"; }
    if m == 7 { return "Aug"; }
    if m == 8 { return "Sep"; }
    if m == 9 { return "Oct"; }
    if m == 10 { return "Nov"; }
    return "Dec";
}

// Reads exactly `count` decimal digits at *i into *out; false if fewer.
private bool ds_digits(str s, i32* i, i32 count, i32* out) {
    i32 v = 0;
    for i32 k = 0; k < count; k++ {
        if *i >= s.len { return false; }
        u8 c = *(s.data + *i);
        if c < '0' || c > '9' { return false; }
        v = v * 10 + cast(i32, c - '0');
        *i = *i + 1;
    }
    *out = v;
    return true;
}

// Parses ISO 8601: YYYY[-MM[-DD]][(T| )HH:mm[:ss[.sss]]][Z|±hh[:]mm].
// A date-only string and one with a trailing Z are UTC; a time without an
// offset is also treated as UTC (the interpreter has no local zone).
// Returns NaN when the whole string is not consumed or a field is invalid.
// Month names, long or abbreviated, for the legacy date forms.
private i32 month_from_name(str s, i32 i, i32 end) {
    if i + 3 > end { return -1; }
    u8 a = ascii_lower_byte(*(s.data + i));
    u8 b = ascii_lower_byte(*(s.data + i + 1));
    u8 c = ascii_lower_byte(*(s.data + i + 2));
    if a == 'j' && b == 'a' && c == 'n' { return 0; }
    if a == 'f' && b == 'e' && c == 'b' { return 1; }
    if a == 'm' && b == 'a' && c == 'r' { return 2; }
    if a == 'a' && b == 'p' && c == 'r' { return 3; }
    if a == 'm' && b == 'a' && c == 'y' { return 4; }
    if a == 'j' && b == 'u' && c == 'n' { return 5; }
    if a == 'j' && b == 'u' && c == 'l' { return 6; }
    if a == 'a' && b == 'u' && c == 'g' { return 7; }
    if a == 's' && b == 'e' && c == 'p' { return 8; }
    if a == 'o' && b == 'c' && c == 't' { return 9; }
    if a == 'n' && b == 'o' && c == 'v' { return 10; }
    if a == 'd' && b == 'e' && c == 'c' { return 11; }
    return -1;
}

private u8 ascii_lower_byte(u8 c) {
    if c >= 'A' && c <= 'Z' { return cast(u8, c + 32); }
    return c;
}

// The legacy date forms the web relies on, chiefly RFC 2822 as used by HTTP
// Date headers ("Tue, 01 Jan 2020 00:00:00 GMT") and the "December 17, 1995"
// spelling. Fields may appear in either order; an absent zone reads as UTC,
// which is the only zone this runtime keeps.
private f64 date_parse_legacy(str s) {
    f64 nan = 0.0 / 0.0;
    i32 i = 0;
    i32 end = s.len;
    i32 month = -1;
    i32 day = -1;
    i64 year = -1000000;
    i32 hour = 0;
    i32 mi = 0;
    i32 sec = 0;
    i32 off_min = 0;
    bool have_time = false;
    while i < end {
        u8 c = *(s.data + i);
        if c == ' ' || c == ',' || c == '(' || c == ')' || c == '-' { i++; continue; }
        if c >= '0' && c <= '9' {
            i32 start = i;
            i32 v = 0;
            while i < end && *(s.data + i) >= '0' && *(s.data + i) <= '9' {
                v = v * 10 + cast(i32, *(s.data + i) - '0');
                i++;
            }
            i32 ndig = i - start;
            if i < end && *(s.data + i) == ':' {
                // a clock time
                hour = v;
                i++;
                if !ds_digits(s, &i, 2, &mi) { return nan; }
                if i < end && *(s.data + i) == ':' {
                    i++;
                    if !ds_digits(s, &i, 2, &sec) { return nan; }
                }
                have_time = true;
            } else if ndig >= 3 {
                year = cast(i64, v);
            } else if day < 0 {
                // a one or two digit number in the first numeric position is
                // the day, even out of range: the check below rejects it
                day = v;
            } else if year == -1000000 {
                year = date_year_expand(cast(i64, v));
            }
            continue;
        }
        i32 m = month_from_name(s, i, end);
        if m >= 0 {
            month = m;
            while i < end && ((*(s.data + i) >= 'a' && *(s.data + i) <= 'z')
                || (*(s.data + i) >= 'A' && *(s.data + i) <= 'Z') || *(s.data + i) == '.') { i++; }
            continue;
        }
        // a zone: GMT / UT / UTC / Z, optionally followed by an offset
        u8 lc = ascii_lower_byte(c);
        if lc == 'g' || lc == 'u' || lc == 'z' {
            while i < end && ((*(s.data + i) >= 'a' && *(s.data + i) <= 'z')
                || (*(s.data + i) >= 'A' && *(s.data + i) <= 'Z')) { i++; }
            continue;
        }
        if c == '+' {
            i++;
            i32 oh = 0;
            i32 om = 0;
            if !ds_digits(s, &i, 2, &oh) { return nan; }
            if i < end && *(s.data + i) == ':' { i++; }
            if !ds_digits(s, &i, 2, &om) { return nan; }
            off_min = oh * 60 + om;
            continue;
        }
        // an alphabetic run that names nothing (a weekday) is skipped
        if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') {
            while i < end && ((*(s.data + i) >= 'a' && *(s.data + i) <= 'z')
                || (*(s.data + i) >= 'A' && *(s.data + i) <= 'Z') || *(s.data + i) == '.') { i++; }
            continue;
        }
        return nan;
    }
    if month < 0 || year == -1000000 { return nan; }
    if day < 0 { day = 1; }
    if month > 11 || day < 1 || day > 31 { return nan; }
    if hour > 24 || mi > 59 || sec > 59 { return nan; }
    ignore have_time;
    f64 t = date_compose(year, month, day, hour, mi, sec, 0);
    return t - cast(f64, off_min) * 60000.0;
}

private f64 date_parse_iso(str s) {
    f64 nan = 0.0 / 0.0;
    i32 i = 0;
    i32 end = s.len;
    while i < end && *(s.data + i) == ' ' { i++; }
    while end > i && *(s.data + end - 1) == ' ' { end--; }
    i32 year = 0;
    if !ds_digits(s, &i, 4, &year) { return date_parse_legacy(s); }
    i32 month = 1;
    i32 day = 1;
    i32 hour = 0;
    i32 min = 0;
    i32 sec = 0;
    i32 ms = 0;
    i32 off_min = 0;
    if i < end && *(s.data + i) == '-' {
        i++;
        if !ds_digits(s, &i, 2, &month) { return nan; }
        if i < end && *(s.data + i) == '-' {
            i++;
            if !ds_digits(s, &i, 2, &day) { return nan; }
        }
    }
    if i < end && (*(s.data + i) == 'T' || *(s.data + i) == ' ') {
        i++;
        if !ds_digits(s, &i, 2, &hour) { return nan; }
        if i >= end || *(s.data + i) != ':' { return nan; }
        i++;
        if !ds_digits(s, &i, 2, &min) { return nan; }
        if i < end && *(s.data + i) == ':' {
            i++;
            if !ds_digits(s, &i, 2, &sec) { return nan; }
            if i < end && *(s.data + i) == '.' {
                i++;
                i32 frac = 0;
                i32 fc = 0;
                while i < end && fc < 3 && *(s.data + i) >= '0' && *(s.data + i) <= '9' {
                    frac = frac * 10 + cast(i32, *(s.data + i) - '0');
                    fc++;
                    i++;
                }
                while fc < 3 { frac = frac * 10; fc++; }
                while i < end && *(s.data + i) >= '0' && *(s.data + i) <= '9' { i++; }
                ms = frac;
            }
        }
        if i < end {
            u8 c = *(s.data + i);
            if c == 'Z' {
                i++;
            } else if c == '+' || c == '-' {
                bool neg = c == '-';
                i++;
                i32 oh = 0;
                i32 om = 0;
                if !ds_digits(s, &i, 2, &oh) { return nan; }
                if i < end && *(s.data + i) == ':' { i++; }
                if !ds_digits(s, &i, 2, &om) { return nan; }
                off_min = oh * 60 + om;
                if neg { off_min = -off_min; }
            }
        }
    }
    if i != end { return date_parse_legacy(s); }
    if month < 1 || month > 12 || day < 1 || day > 31 { return nan; }
    if hour > 24 || min > 59 || sec > 59 { return nan; }
    f64 t = date_compose(cast(i64, year), month - 1, day, hour, min, sec, ms);
    return t - cast(f64, off_min) * 60000.0;   // local field time -> UTC
}

private Value nat_date_ctor(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* d;
    if !value_is_object(thisv) {
        // called as a function rather than a constructor: the current time as
        // a string, with any arguments ignored
        JsObject* tmp = js_new_object(&vm.heap, vm_date_proto(vm));
        vm_push(vm, value_cell(&tmp.head));
        js_set_prop(tmp, bi_atom(vm, "%t"), js_number_value(vm_now_millis(vm)));
        Value r = nat_date_tostring(vmp, callee, value_cell(&tmp.head), null, 0);
        vm_pop(vm);
        return r;
    }
    d = value_as_object(thisv);
    i32 rm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, value_cell(&d.head));
    f64 t;
    if argc == 0 {
        t = vm_now_millis(vm);
    } else if argc == 1 {
        // new Date(string) parses; new Date(number|Date) is a time value
        if value_is_string(*(args)) { t = date_parse_iso(sview(*(args))); }
        else if value_is_object(*(args))
            && props_get(&value_as_object(*(args)).props, bi_atom(vm, "%t")) != null {
            // another Date contributes its time value directly, without the
            // ToPrimitive that would otherwise stringify it
            t = date_ms(vm, *(args));
        } else { t = js_to_number(*(args)); }
    } else {
        i64 y = date_year_expand(cast(i64, js_to_number(*(args))));
        i32 mo = to_int_arg(arg_at(args, argc, 1));
        i32 day = argc > 2 ? to_int_arg(*(args + 2)) : 1;
        i32 hr = argc > 3 ? to_int_arg(*(args + 3)) : 0;
        i32 mi = argc > 4 ? to_int_arg(*(args + 4)) : 0;
        i32 se = argc > 5 ? to_int_arg(*(args + 5)) : 0;
        i32 mms = argc > 6 ? to_int_arg(*(args + 6)) : 0;
        t = date_compose(y, mo, day, hr, mi, se, mms);
    }
    js_set_prop(d, bi_atom(vm, "%t"), value_number(date_clip(t)));
    gc_root_reset(&vm.heap, rm);
    return value_cell(&d.head);
}

private Value nat_date_now(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    // whole milliseconds, as the clock's resolution is finer than that
    return js_number_value(floor(vm_now_millis(vm)));
}

// Date.UTC(year, month=0, day=1, h=0, m=0, s=0, ms=0) -> timestamp.
private Value nat_date_utc(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    if argc == 0 { return value_number(0.0 / 0.0); }
    i64 y = date_year_expand(cast(i64, js_to_number(*(args))));
    i32 mo = argc > 1 ? to_int_arg(*(args + 1)) : 0;
    i32 day = argc > 2 ? to_int_arg(*(args + 2)) : 1;
    i32 hr = argc > 3 ? to_int_arg(*(args + 3)) : 0;
    i32 mi = argc > 4 ? to_int_arg(*(args + 4)) : 0;
    i32 se = argc > 5 ? to_int_arg(*(args + 5)) : 0;
    i32 mms = argc > 6 ? to_int_arg(*(args + 6)) : 0;
    return js_number_value(date_compose(y, mo, day, hr, mi, se, mms));
}

private Value nat_date_gettime(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    return js_number_value(date_ms(vm, thisv));
}

private Value nat_date_getfullyear(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    return js_number_value(cast(f64, date_decompose(date_ms(vm, thisv)).year));
}
private Value nat_date_getmonth(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return value_int(date_decompose(date_ms(as_vm(vmp), thisv)).month);
}
private Value nat_date_getdate(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return value_int(date_decompose(date_ms(as_vm(vmp), thisv)).day);
}
private Value nat_date_getday(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return value_int(date_decompose(date_ms(as_vm(vmp), thisv)).wday);
}
private Value nat_date_gethours(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return value_int(date_decompose(date_ms(as_vm(vmp), thisv)).hour);
}
private Value nat_date_getminutes(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return value_int(date_decompose(date_ms(as_vm(vmp), thisv)).min);
}
private Value nat_date_getseconds(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return value_int(date_decompose(date_ms(as_vm(vmp), thisv)).sec);
}
private Value nat_date_getms(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return value_int(date_decompose(date_ms(as_vm(vmp), thisv)).ms);
}

// --- Date setters ---
//
// Each writes the object's stored time and returns the new value. Fields are
// recomposed through date_compose, which normalises out-of-range values the
// way the specification does (month 12 rolls into the next year, and so on).
// tsmc keeps dates in UTC, so the local and UTC setters share an implementation.

// TimeClip: a time value is a whole number of milliseconds within
// +/-8.64e15; anything outside that, or fractional, is clipped.
private f64 date_clip(f64 t) {
    if t != t { return t; }
    if t > 8.64e15 || t < -8.64e15 { return 0.0 / 0.0; }
    return t < 0.0 ? 0.0 - floor(0.0 - t) : floor(t);
}

private Value date_store(VM* vm, Value thisv, f64 t0) {
    f64 t = date_clip(t0);
    if value_is_object(thisv) {
        js_set_prop(value_as_object(thisv), bi_atom(vm, "%t"), js_number_value(t));
    }
    return js_number_value(t);
}

// field: 0 year, 1 month, 2 day, 3 hour, 4 minute, 5 second, 6 millisecond.
// Later arguments fill the fields below it, as the specification allows.
private Value date_set_field(VM* vm, Value thisv, Value* args, i32 argc, i32 field) {
    f64 cur = date_ms(vm, thisv);
    if cur != cur {
        // Setting the year revives an invalid date, the other fields having
        // nothing to build on; every other setter leaves it invalid.
        if field != 0 { return date_store(vm, thisv, cur); }
        cur = 0.0;
    }
    DateParts p = date_decompose(cur);
    i64 y = p.year;
    i32 mo = p.month;
    i32 day = p.day;
    i32 hr = p.hour;
    i32 mi = p.min;
    i32 se = p.sec;
    i32 ms = p.ms;
    // Every setter has a required first parameter, so calling one with no
    // argument reads undefined and lands on NaN, invalidating the date.
    i32 n = argc > 0 ? argc : 1;
    for i32 i = 0; i < n; i++ {
        i32 slot = field + i;
        if slot > 6 { break; }
        f64 a = js_to_number(arg_at(args, argc, i));
        if a != a {
            return date_store(vm, thisv, 0.0 / 0.0);
        }
        i32 v = cast(i32, a);
        if slot == 0 { y = date_year_expand(cast(i64, a)); }
        else if slot == 1 { mo = v; }
        else if slot == 2 { day = v; }
        else if slot == 3 { hr = v; }
        else if slot == 4 { mi = v; }
        else if slot == 5 { se = v; }
        else { ms = v; }
    }
    return date_store(vm, thisv, date_compose(y, mo, day, hr, mi, se, ms));
}

private Value nat_date_settime(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    return date_store(vm, thisv, js_to_number(arg_at(args, argc, 0)));
}
private Value nat_date_setfullyear(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return date_set_field(as_vm(vmp), thisv, args, argc, 0);
}
private Value nat_date_setmonth(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return date_set_field(as_vm(vmp), thisv, args, argc, 1);
}
private Value nat_date_setdate(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return date_set_field(as_vm(vmp), thisv, args, argc, 2);
}
private Value nat_date_sethours(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return date_set_field(as_vm(vmp), thisv, args, argc, 3);
}
private Value nat_date_setminutes(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return date_set_field(as_vm(vmp), thisv, args, argc, 4);
}
private Value nat_date_setseconds(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return date_set_field(as_vm(vmp), thisv, args, argc, 5);
}
private Value nat_date_setms(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return date_set_field(as_vm(vmp), thisv, args, argc, 6);
}
// Dates are held in UTC, so there is no offset to report.
private Value nat_date_tzoffset(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return value_int(0);
}

private void pad2(str_buf* sb, i32 v) {
    if v < 10 { str_buf_add(sb, "0"); }
    string s = format("{}", v);
    str_buf_add(sb, s);
    free(s);
}

// toJSON reports an invalid date as null rather than throwing, unlike
// toISOString which it otherwise defers to.
private Value nat_date_tojson(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    f64 t = date_ms(vm, thisv);
    if t != t { return value_null(); }
    return nat_date_toiso(vmp, callee, thisv, args, argc);
}

private Value nat_date_toiso(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    f64 t0 = date_ms(vm, thisv);
    if t0 != t0 {
        vm_throw_error(vm, ERR_RANGE, "Invalid time value");
        return value_undefined();
    }
    DateParts d = date_decompose(t0);
    str_buf sb;
    str_buf_init(&sb);
    // A year outside 0..9999 uses the expanded six-digit signed form.
    if d.year < 0 || d.year > 9999 {
        i64 ay = d.year < 0 ? 0 - d.year : d.year;
        str_buf_add(&sb, d.year < 0 ? "-" : "+");
        string ys = format("{}", ay);
        str yv = ys;
        for i32 i = yv.len; i < 6; i++ { str_buf_add(&sb, "0"); }
        str_buf_add(&sb, yv);
        free(ys);
    } else {
        string y = format("{}", d.year);
        if d.year < 1000 { str_buf_add(&sb, "0"); }
        if d.year < 100 { str_buf_add(&sb, "0"); }
        if d.year < 10 { str_buf_add(&sb, "0"); }
        str_buf_add(&sb, y);
        free(y);
    }
    str_buf_add(&sb, "-");
    pad2(&sb, d.month + 1);
    str_buf_add(&sb, "-");
    pad2(&sb, d.day);
    str_buf_add(&sb, "T");
    pad2(&sb, d.hour);
    str_buf_add(&sb, ":");
    pad2(&sb, d.min);
    str_buf_add(&sb, ":");
    pad2(&sb, d.sec);
    str_buf_add(&sb, ".");
    if d.ms < 100 { str_buf_add(&sb, "0"); }
    if d.ms < 10 { str_buf_add(&sb, "0"); }
    string mss = format("{}", d.ms);
    str_buf_add(&sb, mss);
    free(mss);
    str_buf_add(&sb, "Z");
    Value r = new_str(vm, str_buf_to_str(&sb));
    str_buf_free(&sb);
    return r;
}

private Value nat_date_parse(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    Value a0 = arg_at(args, argc, 0);
    if !value_is_string(a0) { return value_number(0.0 / 0.0); }
    return value_number(date_parse_iso(sview(a0)));
}

// Appends a 4+-digit year (zero-padded to 4 like the ISO/toString forms).
private void date_fmt_year(str_buf* sb, i64 y) {
    if y < 0 { str_buf_add(sb, "-"); y = -y; }
    if y < 1000 { str_buf_add(sb, "0"); }
    if y < 100 { str_buf_add(sb, "0"); }
    if y < 10 { str_buf_add(sb, "0"); }
    string ys = format("{}", y);
    str_buf_add(sb, ys);
    free(ys);
}

// "Thu Jan 01 1970"
private void date_fmt_datepart(str_buf* sb, DateParts d) {
    str_buf_add(sb, wday_abbr(d.wday));
    str_buf_add(sb, " ");
    str_buf_add(sb, month_abbr(d.month));
    str_buf_add(sb, " ");
    pad2(sb, d.day);
    str_buf_add(sb, " ");
    date_fmt_year(sb, d.year);
}

// "00:00:00 GMT+0000 (Coordinated Universal Time)"
private void date_fmt_timepart(str_buf* sb, DateParts d) {
    pad2(sb, d.hour);
    str_buf_add(sb, ":");
    pad2(sb, d.min);
    str_buf_add(sb, ":");
    pad2(sb, d.sec);
    str_buf_add(sb, " GMT+0000 (Coordinated Universal Time)");
}

// Shared entry for the toString family. mode: 0 full, 1 date, 2 time,
// 3 UTC (RFC 7231), 4 locale-date, 5 locale-time, 6 locale full.
private Value date_string(VM* vm, Value thisv, i32 mode) {
    f64 t = date_ms(vm, thisv);
    if t != t { return new_str(vm, "Invalid Date"); }
    DateParts d = date_decompose(t);
    str_buf sb;
    str_buf_init(&sb);
    if mode == 0 {
        date_fmt_datepart(&sb, d);
        str_buf_add(&sb, " ");
        date_fmt_timepart(&sb, d);
    } else if mode == 1 {
        date_fmt_datepart(&sb, d);
    } else if mode == 2 {
        date_fmt_timepart(&sb, d);
    } else if mode == 3 {
        str_buf_add(&sb, wday_abbr(d.wday));
        str_buf_add(&sb, ", ");
        pad2(&sb, d.day);
        str_buf_add(&sb, " ");
        str_buf_add(&sb, month_abbr(d.month));
        str_buf_add(&sb, " ");
        date_fmt_year(&sb, d.year);
        str_buf_add(&sb, " ");
        pad2(&sb, d.hour);
        str_buf_add(&sb, ":");
        pad2(&sb, d.min);
        str_buf_add(&sb, ":");
        pad2(&sb, d.sec);
        str_buf_add(&sb, " GMT");
    } else {
        // locale forms: en-US numeric, e.g. "1/1/1970", "12:00:00 AM"
        bool want_date = mode == 4 || mode == 6;
        bool want_time = mode == 5 || mode == 6;
        if want_date {
            string ds = format("{}/{}/{}", d.month + 1, d.day, d.year);
            str_buf_add(&sb, ds);
            free(ds);
        }
        if want_date && want_time { str_buf_add(&sb, ", "); }
        if want_time {
            i32 h12 = d.hour % 12;
            if h12 == 0 { h12 = 12; }
            string hs = format("{}", h12);
            str_buf_add(&sb, hs);
            free(hs);
            str_buf_add(&sb, ":");
            pad2(&sb, d.min);
            str_buf_add(&sb, ":");
            pad2(&sb, d.sec);
            str_buf_add(&sb, d.hour < 12 ? " AM" : " PM");
        }
    }
    Value r = new_str(vm, str_buf_to_str(&sb));
    str_buf_free(&sb);
    return r;
}

private Value nat_date_tostring(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return date_string(as_vm(vmp), thisv, 0);
}
private Value nat_date_todatestring(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return date_string(as_vm(vmp), thisv, 1);
}
private Value nat_date_totimestring(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return date_string(as_vm(vmp), thisv, 2);
}
private Value nat_date_toutcstring(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return date_string(as_vm(vmp), thisv, 3);
}
private Value nat_date_tolocaledate(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return date_string(as_vm(vmp), thisv, 4);
}
private Value nat_date_tolocaletime(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return date_string(as_vm(vmp), thisv, 5);
}
private Value nat_date_tolocalestring(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return date_string(as_vm(vmp), thisv, 6);
}

// Date.prototype[Symbol.toPrimitive]: a "number" hint takes valueOf (the
// timestamp), while "string" and "default" take toString — so `date +
// date` concatenates strings rather than adding timestamps.
private Value nat_date_toprimitive(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value hint = arg_at(args, argc, 0);
    bool number = value_is_string(hint) && str_equal(sview(hint), "number");
    u32 key = number ? bi_atom(vm, "valueOf") : bi_atom(vm, "toString");
    Value m;
    if !vm_get_prop_value(vm, thisv, key, &m) { return value_undefined(); }
    if !value_is_callable(m) {
        vm_throw_error(vm, ERR_TYPE, "Date coercion method is not callable");
        return value_undefined();
    }
    Value dummy = value_undefined();
    return vm_call_value(vm, m, thisv, &dummy, 0);
}

// --- RegExp -----------------------------------------------------------------------------

private Value nat_regexp_ctor(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value pat = arg_at(args, argc, 0);
    if vm_is_regexp(vm, pat) && argc < 2 { return pat; }
    i32 rm = gc_root_mark(&vm.heap);
    Value src;
    if vm_is_regexp(vm, pat) {
        ignore js_get_prop(value_as_object(pat), vm_atom(vm, "source"), &src);
    } else if value_is_undefined(pat) {
        src = new_str(vm, "");
    } else {
        src = js_to_string_value(vm, pat);
    }
    gc_root(&vm.heap, src);
    Value flagsv = arg_at(args, argc, 1);
    str flags = "";
    if !value_is_undefined(flagsv) {
        Value fv = js_to_string_value(vm, flagsv);
        gc_root(&vm.heap, fv);
        flags = sview(fv);
    }
    Value re = vm_new_regexp(vm, sview(src), flags);
    gc_root_reset(&vm.heap, rm);
    return re;
}

// Runs the compiled prog; on match builds a result array with index +
// input, advances lastIndex for global/sticky. Returns null value on
// no match. `re` and `subject` stay rooted by the caller.
// [start, end] of a capture in UTF-16 units, or undefined for a group that
// did not take part.
private Value match_span(VM* vm, GcString* sg, bool ascii, i32 gs, i32 ge) {
    if gs < 0 { return value_undefined(); }
    str s = gc_string_view(sg);
    JsObject* pair = js_new_array(&vm.heap, vm.array_proto);
    js_array_set(pair, 0, value_int(ascii ? gs : u16_byte_to_unit_cur(s, gs, &sg.cur_u, &sg.cur_off)));
    js_array_set(pair, 1, value_int(ascii ? ge : u16_byte_to_unit_cur(s, ge, &sg.cur_u, &sg.cur_off)));
    return value_cell(&pair.head);
}

private Value regexp_exec_impl(VM* vm, Value re, Value subjectv, bool build) {
    RegexProg* prog = vm_regexp_prog(vm, re);
    if prog == null { return value_null(); }
    GcString* sg = value_as_string(subjectv);
    str s = gc_string_view(sg);
    // lastIndex, index and the indices are UTF-16 unit offsets; the matcher
    // works in bytes, and the string's cursor carries the conversions
    bool ascii = sg.u16len == sg.len;
    i32 start = 0;
    Value liv;
    if js_get_prop(value_as_object(re), vm_atom_lastindex(vm), &liv) {
        if regex_is_global(prog) || regex_is_sticky(prog) { start = to_int_arg(liv); }
    }
    if start < 0 { start = 0; }
    i32 ncap = 2 * (regex_ngroups(prog) + 1);
    i32* caps = alloc<i32>(ncap);
    bool ok = false;
    if start <= sg.u16len {
        i32 start_b = ascii ? start : u16_offset_cur(s, start, &sg.cur_u, &sg.cur_off);
        // a sticky match cannot begin inside a surrogate pair, which has no
        // byte offset of its own
        bool mid_pair = !ascii && regex_is_sticky(prog)
            && u16_byte_to_unit_cur(s, start_b, &sg.cur_u, &sg.cur_off) != start;
        if !mid_pair { ok = regex_exec(prog, s, start_b, caps); }
    }
    if !ok {
        free(caps);
        if regex_is_global(prog) || regex_is_sticky(prog) {
            js_set_prop(value_as_object(re), vm_atom_lastindex(vm), value_int(0));
        }
        return value_null();
    }
    if !build {
        // test(): the match's extent is all that is wanted
        if regex_is_global(prog) || regex_is_sticky(prog) {
            i32 end_u = ascii ? *(caps + 1) : u16_byte_to_unit_cur(s, *(caps + 1), &sg.cur_u, &sg.cur_off);
            js_set_prop(value_as_object(re), vm_atom_lastindex(vm), value_int(end_u));
        }
        free(caps);
        return value_bool(true);
    }
    JsObject* arr = js_new_array(&vm.heap, vm.array_proto);
    i32 rm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, value_cell(&arr.head));
    i32 ng = regex_ngroups(prog);
    for i32 g = 0; g <= ng; g++ {
        i32 gs = *(caps + 2 * g);
        i32 ge = *(caps + 2 * g + 1);
        if gs < 0 {
            js_array_set(arr, g, value_undefined());
        } else {
            str sub;
            sub.data = s.data + gs;
            sub.len = ge - gs;
            js_array_set(arr, g, new_str(vm, sub));
        }
    }
    i32 index_u = ascii ? *(caps + 0) : u16_byte_to_unit_cur(s, *(caps + 0), &sg.cur_u, &sg.cur_off);
    js_set_prop(arr, vm_atom_index(vm), value_int(index_u));
    js_set_prop(arr, bi_atom(vm, "input"), subjectv);
    // result.groups: undefined unless the pattern has named groups
    if regex_has_named(prog) {
        JsObject* groups = js_new_object(&vm.heap, null);
        js_set_prop(arr, bi_atom(vm, "groups"), value_cell(&groups.head));
        for i32 g = 1; g <= ng; g++ {
            str nm = regex_group_name(prog, g);
            if nm.len > 0 {
                i32 gs = *(caps + 2 * g);
                i32 ge = *(caps + 2 * g + 1);
                Value v = value_undefined();
                if gs >= 0 {
                    str sub;
                    sub.data = s.data + gs;
                    sub.len = ge - gs;
                    v = new_str(vm, sub);
                }
                js_set_prop(groups, bi_atom(vm, nm), v);
            }
        }
    } else {
        js_set_prop(arr, bi_atom(vm, "groups"), value_undefined());
    }
    // result.indices (d flag): [start, end] per group, and the same by name
    // under indices.groups
    if regex_has_indices(prog) {
        JsObject* ind = js_new_array(&vm.heap, vm.array_proto);
        js_set_prop(arr, bi_atom(vm, "indices"), value_cell(&ind.head));
        for i32 g = 0; g <= ng; g++ {
            js_array_set(ind, g, match_span(vm, sg, ascii, *(caps + 2 * g), *(caps + 2 * g + 1)));
        }
        if regex_has_named(prog) {
            JsObject* ig = js_new_object(&vm.heap, null);
            js_set_prop(ind, bi_atom(vm, "groups"), value_cell(&ig.head));
            for i32 g = 1; g <= ng; g++ {
                str nm = regex_group_name(prog, g);
                if nm.len > 0 {
                    js_set_prop(ig, bi_atom(vm, nm), match_span(vm, sg, ascii, *(caps + 2 * g), *(caps + 2 * g + 1)));
                }
            }
        } else {
            js_set_prop(ind, bi_atom(vm, "groups"), value_undefined());
        }
    }
    if regex_is_global(prog) || regex_is_sticky(prog) {
        i32 end_u = ascii ? *(caps + 1) : u16_byte_to_unit_cur(s, *(caps + 1), &sg.cur_u, &sg.cur_off);
        js_set_prop(value_as_object(re), vm_atom_lastindex(vm), value_int(end_u));
    }
    free(caps);
    gc_root_reset(&vm.heap, rm);
    return value_cell(&arr.head);
}

private Value nat_regexp_exec(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    if !vm_is_regexp(vm, thisv) {
        vm_throw_error(vm, ERR_TYPE, "exec on a non-regexp");
        return value_undefined();
    }
    i32 rm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, thisv);
    Value sv2 = js_to_string_value(vm, arg_at(args, argc, 0));
    gc_root(&vm.heap, sv2);
    Value r = regexp_exec_impl(vm, thisv, sv2, true);
    gc_root_reset(&vm.heap, rm);
    return r;
}

private Value nat_regexp_test(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    if !vm_is_regexp(vm, thisv) {
        vm_throw_error(vm, ERR_TYPE, "test on a non-regexp");
        return value_undefined();
    }
    i32 rm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, thisv);
    Value sv2 = js_to_string_value(vm, arg_at(args, argc, 0));
    gc_root(&vm.heap, sv2);
    Value r = regexp_exec_impl(vm, thisv, sv2, false);
    gc_root_reset(&vm.heap, rm);
    return value_bool(!value_is_null(r));
}

private Value nat_regexp_tostring(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 rm = gc_root_mark(&vm.heap);
    Value src;
    Value flg;
    ignore js_get_prop(value_as_object(thisv), vm_atom(vm, "source"), &src);
    ignore js_get_prop(value_as_object(thisv), vm_atom(vm, "flags"), &flg);
    str_buf sb;
    str_buf_init(&sb);
    str_buf_add(&sb, "/");
    if value_is_string(src) { str_buf_add(&sb, sview(src)); }
    str_buf_add(&sb, "/");
    if value_is_string(flg) { str_buf_add(&sb, sview(flg)); }
    Value r = new_str(vm, str_buf_to_str(&sb));
    str_buf_free(&sb);
    gc_root_reset(&vm.heap, rm);
    return r;
}

// String.prototype.match / matchAll / search / split(regex) /
// replace(regex): coerce a RegExp argument and drive exec.

private Value str_regexp_arg(VM* vm, Value v) {
    if vm_is_regexp(vm, v) { return v; }
    i32 rm = gc_root_mark(&vm.heap);
    Value sv2 = js_to_string_value(vm, v);
    gc_root(&vm.heap, sv2);
    Value re = vm_new_regexp(vm, sview(sv2), "");
    gc_root_reset(&vm.heap, rm);
    return re;
}

private Value nat_str_match(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 rm = gc_root_mark(&vm.heap);
    Value sv2 = js_to_string_value(vm, thisv);
    gc_root(&vm.heap, sv2);
    Value re = str_regexp_arg(vm, arg_at(args, argc, 0));
    if vm.has_pending { gc_root_reset(&vm.heap, rm); return value_undefined(); }
    gc_root(&vm.heap, re);
    RegexProg* prog = vm_regexp_prog(vm, re);
    if prog != null && regex_is_global(prog) {
        // return an array of all whole matches
        JsObject* out = js_new_array(&vm.heap, vm.array_proto);
        gc_root(&vm.heap, value_cell(&out.head));
        js_set_prop(value_as_object(re), vm_atom_lastindex(vm), value_int(0));
        i32 n = 0;
        i32 guard = 0;
        while guard < 1000000 {
            guard++;
            Value mv = regexp_exec_impl(vm, re, sv2, true);
            if value_is_null(mv) { break; }
            gc_root(&vm.heap, mv);
            Value whole = js_array_get(value_as_object(mv), 0);
            js_array_set(out, n, whole);
            n++;
            // advance past a zero-width match so lastIndex progresses
            if value_is_string(whole) && value_as_string(whole).len == 0 {
                Value liv;
                ignore js_get_prop(value_as_object(re), vm_atom_lastindex(vm), &liv);
                js_set_prop(value_as_object(re), vm_atom_lastindex(vm),
                    value_int(to_int_arg(liv) + 1));
            }
        }
        gc_root_reset(&vm.heap, rm);
        if n == 0 { return value_null(); }
        return value_cell(&out.head);
    }
    Value r = regexp_exec_impl(vm, re, sv2, true);
    gc_root_reset(&vm.heap, rm);
    return r;
}

private Value nat_str_matchall(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 rm = gc_root_mark(&vm.heap);
    Value sv2 = js_to_string_value(vm, thisv);
    gc_root(&vm.heap, sv2);
    Value re = str_regexp_arg(vm, arg_at(args, argc, 0));
    if vm.has_pending { gc_root_reset(&vm.heap, rm); return value_undefined(); }
    gc_root(&vm.heap, re);
    // matchAll insists on /g: a non-global regex would loop on one match
    Value arg0 = arg_at(args, argc, 0);
    if value_is_object(arg0) && vm_regexp_prog(vm, arg0) != null
        && !regex_is_global(vm_regexp_prog(vm, arg0)) {
        gc_root_reset(&vm.heap, rm);
        vm_throw_error(vm, ERR_TYPE, "matchAll requires a global regular expression");
        return value_undefined();
    }
    JsObject* out = js_new_array(&vm.heap, vm.array_proto);
    gc_root(&vm.heap, value_cell(&out.head));
    js_set_prop(value_as_object(re), vm_atom_lastindex(vm), value_int(0));
    RegexProg* prog = vm_regexp_prog(vm, re);
    bool global = prog != null && regex_is_global(prog);
    i32 n = 0;
    i32 guard = 0;
    while guard < 1000000 {
        guard++;
        Value m = regexp_exec_impl(vm, re, sv2, true);
        if value_is_null(m) { break; }
        gc_root(&vm.heap, m);
        js_array_set(out, n, m);
        n++;
        if !global { break; }
        Value whole = js_array_get(value_as_object(m), 0);
        if value_is_string(whole) && value_as_string(whole).len == 0 {
            Value liv;
            ignore js_get_prop(value_as_object(re), vm_atom_lastindex(vm), &liv);
            js_set_prop(value_as_object(re), vm_atom_lastindex(vm), value_int(to_int_arg(liv) + 1));
        }
    }
    Value it = make_index_iterator_of(vm, value_cell(&out.head), 0, ITER_KIND_REGEXP);
    gc_root_reset(&vm.heap, rm);
    return it;
}

private Value nat_str_search(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 rm = gc_root_mark(&vm.heap);
    Value sv2 = js_to_string_value(vm, thisv);
    gc_root(&vm.heap, sv2);
    Value re = str_regexp_arg(vm, arg_at(args, argc, 0));
    if vm.has_pending { gc_root_reset(&vm.heap, rm); return value_undefined(); }
    gc_root(&vm.heap, re);
    RegexProg* prog = vm_regexp_prog(vm, re);
    i32 result = -1;
    if prog != null {
        i32 ncap = 2 * (regex_ngroups(prog) + 1);
        i32* caps = alloc<i32>(ncap);
        // the index in UTF-16 units, as every other match reports it
        if regex_exec(prog, sview(sv2), 0, caps) { result = u16_byte_to_unit(sview(sv2), *(caps + 0)); }
        free(caps);
    }
    gc_root_reset(&vm.heap, rm);
    return value_int(result);
}

// Substitutes $1..$99, $&, $$, and $<name> in a replacement template.
private void append_replacement(VM* vm, str_buf* sb, str tmpl, str subject, i32* caps, i32 ng, RegexProg* prog) {
    i32 i = 0;
    while i < tmpl.len {
        u8 c = *(tmpl.data + i);
        if c == '$' && i + 1 < tmpl.len {
            u8 n = *(tmpl.data + i + 1);
            if n == '$' { str_buf_add(sb, "$"); i += 2; continue; }
            if n == '<' && prog != null && regex_has_named(prog) {
                // $<name>
                i32 j = i + 2;
                while j < tmpl.len && *(tmpl.data + j) != '>' { j++; }
                if j < tmpl.len {
                    str name;
                    name.data = tmpl.data + i + 2;
                    name.len = j - (i + 2);
                    i32 g = regex_group_index(prog, name);
                    if g >= 1 {
                        i32 gs = *(caps + 2 * g);
                        i32 ge = *(caps + 2 * g + 1);
                        if gs >= 0 {
                            str sub;
                            sub.data = subject.data + gs;
                            sub.len = ge - gs;
                            str_buf_add(sb, sub);
                        }
                    }
                    i = j + 1;
                    continue;
                }
            }
            if n == '&' {
                str m;
                m.data = subject.data + *(caps + 0);
                m.len = *(caps + 1) - *(caps + 0);
                str_buf_add(sb, m);
                i += 2;
                continue;
            }
            if n == 96 {
                // $` — the part of the subject before the match
                str before;
                before.data = subject.data;
                before.len = *(caps + 0);
                str_buf_add(sb, before);
                i += 2;
                continue;
            }
            if n == 39 {
                // $' — the part of the subject after the match
                str after;
                after.data = subject.data + *(caps + 1);
                after.len = subject.len - *(caps + 1);
                str_buf_add(sb, after);
                i += 2;
                continue;
            }
            if n >= '0' && n <= '9' {
                i32 nd = n;
                i32 g = nd - '0';
                i32 adv = 2;
                if i + 2 < tmpl.len {
                    u8 n2 = *(tmpl.data + i + 2);
                    if n2 >= '0' && n2 <= '9' {
                        i32 n2d = n2;
                        i32 g2 = g * 10 + (n2d - '0');
                        if g2 <= ng { g = g2; adv = 3; }
                    }
                }
                if g >= 1 && g <= ng {
                    i32 gs = *(caps + 2 * g);
                    i32 ge = *(caps + 2 * g + 1);
                    if gs >= 0 {
                        str sub;
                        sub.data = subject.data + gs;
                        sub.len = ge - gs;
                        str_buf_add(sb, sub);
                    }
                    i += adv;
                    continue;
                }
            }
        }
        str one;
        one.data = tmpl.data + i;
        one.len = 1;
        str_buf_add(sb, one);
        i++;
    }
}

private Value regexp_replace(VM* vm, Value sv2, Value re, Value repl) {
    RegexProg* prog = vm_regexp_prog(vm, re);
    if prog == null { return sv2; }
    str s = sview(sv2);
    bool global = regex_is_global(prog);
    bool fn_repl = value_is_callable(repl);
    i32 ng = regex_ngroups(prog);
    i32 ncap = 2 * (ng + 1);
    i32* caps = alloc<i32>(ncap);
    str_buf sb;
    str_buf_init(&sb);
    i32 rm = gc_root_mark(&vm.heap);
    i32 pos = 0;
    Value rtmpl = value_undefined();
    if !fn_repl {
        rtmpl = js_to_string_value(vm, repl);
        gc_root(&vm.heap, rtmpl);
    }
    while pos <= s.len {
        if !regex_exec(prog, s, pos, caps) { break; }
        i32 ms = *(caps + 0);
        i32 me = *(caps + 1);
        str pre;
        pre.data = s.data + pos;
        pre.len = ms - pos;
        str_buf_add(&sb, pre);
        if fn_repl {
            // (match, ...groups, offset, string [, namedGroups])
            bool named = regex_has_named(prog);
            i32 nargs = ng + 3 + (named ? 1 : 0);
            Value* ca = alloc<Value>(nargs);
            for i32 g = 0; g <= ng; g++ {
                i32 gs = *(caps + 2 * g);
                i32 ge = *(caps + 2 * g + 1);
                if gs < 0 {
                    *(ca + g) = value_undefined();
                } else {
                    str sub;
                    sub.data = s.data + gs;
                    sub.len = ge - gs;
                    *(ca + g) = new_str(vm, sub);
                    // ca is plain memory the collector does not see
                    gc_root(&vm.heap, *(ca + g));
                }
            }
            *(ca + ng + 1) = value_int(ms);
            *(ca + ng + 2) = sv2;
            if named {
                JsObject* groups = js_new_object(&vm.heap, null);
                Value gv = value_cell(&groups.head);
                gc_root(&vm.heap, gv);
                for i32 g = 1; g <= ng; g++ {
                    str nm = regex_group_name(prog, g);
                    if nm.len > 0 {
                        i32 gs = *(caps + 2 * g);
                        Value gval = value_undefined();
                        if gs >= 0 {
                            str sub;
                            sub.data = s.data + gs;
                            sub.len = *(caps + 2 * g + 1) - gs;
                            gval = new_str(vm, sub);
                        }
                        js_set_prop(groups, bi_atom(vm, nm), gval);
                    }
                }
                *(ca + ng + 3) = gv;
            }
            Value fr = vm_call_value(vm, repl, value_undefined(), ca, nargs);
            free(ca);
            if vm.has_pending { break; }
            gc_root(&vm.heap, fr);
            Value frs = js_to_string_value(vm, fr);
            gc_root(&vm.heap, frs);
            str_buf_add(&sb, sview(frs));
        } else {
            append_replacement(vm, &sb, sview(rtmpl), s, caps, ng, prog);
        }
        if me > ms {
            pos = me;
        } else {
            // zero-width match, here or ahead of where the search began:
            // the next search starts one past it, the char between kept
            pos = ms;
            if pos < s.len {
                str one;
                one.data = s.data + pos;
                one.len = 1;
                str_buf_add(&sb, one);
            }
            pos++;
        }
        if !global { break; }
    }
    str tail;
    tail.data = s.data + pos;
    tail.len = s.len - pos;
    if pos <= s.len { str_buf_add(&sb, tail); }
    Value r = new_str(vm, str_buf_to_str(&sb));
    str_buf_free(&sb);
    free(caps);
    gc_root_reset(&vm.heap, rm);
    return r;
}

// Extends String.prototype.replace to accept a RegExp first argument.
private Value nat_str_replace_x(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value pat = arg_at(args, argc, 0);
    if vm_is_regexp(vm, pat) {
        i32 rm = gc_root_mark(&vm.heap);
        Value sv2 = js_to_string_value(vm, thisv);
        gc_root(&vm.heap, sv2);
        Value r = regexp_replace(vm, sv2, pat, arg_at(args, argc, 1));
        gc_root_reset(&vm.heap, rm);
        return r;
    }
    return str_replace_impl(vm, thisv, args, argc, false);
}

// Extends String.prototype.replaceAll to accept a RegExp, which must be global.
private Value nat_str_replaceall_x(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value pat = arg_at(args, argc, 0);
    if vm_is_regexp(vm, pat) {
        Value g;
        bool is_global = js_get_prop(value_as_object(pat), bi_atom(vm, "global"), &g)
            && value_is_true(g);
        if !is_global {
            vm_throw_error(vm, ERR_TYPE,
                "replaceAll must be called with a global RegExp");
            return value_undefined();
        }
        i32 rm = gc_root_mark(&vm.heap);
        Value sv2 = js_to_string_value(vm, thisv);
        gc_root(&vm.heap, sv2);
        Value r = regexp_replace(vm, sv2, pat, arg_at(args, argc, 1));
        gc_root_reset(&vm.heap, rm);
        return r;
    }
    return str_replace_impl(vm, thisv, args, argc, true);
}

private Value nat_str_split_x(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value sep = arg_at(args, argc, 0);
    if !vm_is_regexp(vm, sep) {
        return nat_str_split(vmp, callee, thisv, args, argc);
    }
    i32 rm = gc_root_mark(&vm.heap);
    Value sv2 = js_to_string_value(vm, thisv);
    gc_root(&vm.heap, sv2);
    str s = sview(sv2);
    RegexProg* prog = vm_regexp_prog(vm, sep);
    JsObject* out = js_new_array(&vm.heap, vm.array_proto);
    gc_root(&vm.heap, value_cell(&out.head));
    i32 ncap = 2 * (regex_ngroups(prog) + 1);
    i32* caps = alloc<i32>(ncap);
    i32 last = 0;
    i32 pos = 0;
    i32 n = 0;
    // an explicit limit caps the number of entries produced
    i32 limit = 0 - 1;
    Value lv = arg_at(args, argc, 1);
    if !value_is_undefined(lv) {
        limit = to_int_arg(lv);
        if limit < 0 { limit = 0; }
    }
    i32 ngrp = regex_ngroups(prog);
    // the search stops before the end, so a separator matching there adds no
    // trailing empty entry
    while pos < s.len {
        if limit >= 0 && n >= limit { break; }
        if !regex_exec(prog, s, pos, caps) { break; }
        i32 ms = *(caps + 0);
        i32 me = *(caps + 1);
        if me == last && ms == last {
            pos++;
            continue;
        }
        str part;
        part.data = s.data + last;
        part.len = ms - last;
        js_array_set(out, n, new_str(vm, part));
        n++;
        // a capturing separator contributes its groups to the result
        for i32 g = 1; g <= ngrp; g++ {
            if limit >= 0 && n >= limit { break; }
            i32 gs = *(caps + 2 * g);
            if gs < 0 {
                js_array_set(out, n, value_undefined());
            } else {
                str cs;
                cs.data = s.data + gs;
                cs.len = *(caps + 2 * g + 1) - gs;
                js_array_set(out, n, new_str(vm, cs));
            }
            n++;
        }
        last = me;
        pos = me > pos ? me : pos + 1;
    }
    if limit < 0 || n < limit {
        str tail;
        tail.data = s.data + last;
        tail.len = s.len - last;
        js_array_set(out, n, new_str(vm, tail));
    }
    free(caps);
    gc_root_reset(&vm.heap, rm);
    return value_cell(&out.head);
}

// --- install -------------------------------------------------------------------------------------

// Built-in methods/statics/accessors are non-enumerable but writable
// and configurable, matching how JS specifies them.
const u8 METHOD_ATTRS = PROP_WRITABLE | PROP_CONFIGURABLE;

private void def_method(VM* vm, JsObject* obj, str name, NativeFn f) {
    JsNative* n = js_new_native(&vm.heap, f, name);
    props_set_desc(&obj.props, bi_atom(vm, name), value_cell(&n.head), METHOD_ATTRS);
}

// A builtin's Symbol.toStringTag: non-enumerable and non-writable, but
// configurable, as the spec defines them.
private void def_tag(VM* vm, JsObject* obj, str tag) {
    props_set_desc(&obj.props, vm_sym_to_string_tag_id(vm), new_str(vm, tag), PROP_CONFIGURABLE);
}

private JsNative* def_global_fn(VM* vm, str name, NativeFn f) {
    JsNative* n = js_new_native(&vm.heap, f, name);
    vm_set_global(vm, name, value_cell(&n.head));
    return n;
}

private void def_static(VM* vm, JsNative* ctor, str name, NativeFn f) {
    JsNative* m = js_new_native(&vm.heap, f, name);
    props_set_desc(&ctor.props, bi_atom(vm, name), value_cell(&m.head), METHOD_ATTRS);
}

// Installs the entry file's __filename / __dirname as global bindings.
// These are entry-scoped, not per-module: imported modules see the entry
// file's paths (documented in doc/PLAN_M16_node_globals.md). They are hidden
// from the global object, because in Node they are module-scoped: a bare
// __dirname resolves, while globalThis.__dirname is undefined.
void builtins_set_entry(VM* vm, str filename, str dirname) {
    vm_set_global(vm, "__filename", new_str(vm, filename));
    vm_set_global(vm, "__dirname", new_str(vm, dirname));
    vm_hide_global(vm, "__filename");
    vm_hide_global(vm, "__dirname");

    // The entry runs as a script here, where node runs it as a module, so it
    // would otherwise have no `module` or `exports` at all -- and
    // `require.main === module`, the standard way a file asks whether it is
    // the one that was run, throws a ReferenceError. They are hidden from the
    // global object for the same reason __dirname is: module scope.
    JsObject* m = js_new_object(&vm.heap, vm.object_proto);
    vm_push(vm, value_cell(&m.head));
    JsObject* ex = js_new_object(&vm.heap, vm.object_proto);
    js_set_prop(m, bi_atom(vm, "exports"), value_cell(&ex.head));
    js_set_prop(m, bi_atom(vm, "id"), new_str(vm, "."));
    js_set_prop(m, bi_atom(vm, "filename"), new_str(vm, filename));
    js_set_prop(m, bi_atom(vm, "loaded"), value_bool(false));
    JsObject* kids = js_new_array(&vm.heap, vm.array_proto);
    js_set_prop(m, bi_atom(vm, "children"), value_cell(&kids.head));
    vm_set_main_module(vm, m);
    vm_set_global(vm, "module", value_cell(&m.head));
    vm_set_global(vm, "exports", value_cell(&ex.head));
    vm_hide_global(vm, "module");
    vm_hide_global(vm, "exports");
    vm_pop(vm);
}

// Constants (e.g. Math.PI): non-writable, non-enumerable, non-configurable.
private void def_value(VM* vm, JsObject* obj, str name, Value v) {
    props_set_desc(&obj.props, bi_atom(vm, name), v, 0);
}

// Numeric constant on a constructor (e.g. Number.MAX_VALUE): same frozen
// attributes as def_value, but the props live on a JsNative ctor.
private void num_const(VM* vm, JsNative* ctor, str name, f64 v) {
    props_set_desc(&ctor.props, bi_atom(vm, name), value_number(v), 0);
}

// Links a prototype back to its constructor (proto.constructor = ctor).
private void link_ctor(VM* vm, JsObject* proto, JsNative* ctor) {
    props_set_desc(&proto.props, bi_atom(vm, "constructor"), value_cell(&ctor.head), METHOD_ATTRS);
}

// Installs a getter-only accessor property (non-enumerable, configurable).
private void def_accessor(VM* vm, JsObject* obj, str name, NativeFn getter) {
    JsNative* g = js_new_native(&vm.heap, getter, name);
    // keep the getter alive across the accessor allocation, which can GC
    vm_push(vm, value_cell(&g.head));
    JsAccessor* ac = js_new_accessor(&vm.heap);
    gc_barrier(&ac.head, value_cell(&g.head));
    ac.get = value_cell(&g.head);
    props_set_desc(&obj.props, bi_atom(vm, name), value_cell(&ac.head), PROP_CONFIGURABLE);
    vm_pop(vm);
}

// --- process ----------------------------------------------------------------
//
// A Node-like `process` global. OS facilities (pid, cwd, environment)
// are reached through platform externs behind `when`; the monotonic
// clock is the reactor's (os_time.mc).

private u64 os_mono_ns() { return vm_clock_ns(); }

// Enumerable data property (the normal writable/enumerable/configurable
// shape), as opposed to def_value's frozen constants.
private void def_value_enum(VM* vm, JsObject* obj, str name, Value v) {
    props_set_desc(&obj.props, bi_atom(vm, name), v, PROP_DEFAULT);
}

// Splits a "NAME=VALUE" entry and adds it to the env object. `env` must be
// reachable (rooted) already; new_str is the only collecting allocation.
private void env_add(VM* vm, JsObject* env, str entry) {
    if entry.len == 0 { return; }
    // Windows exposes drive-cwd pseudo-vars like "=C:=..."; skip them.
    if *(entry.data) == '=' { return; }
    i32 eq = -1;
    for i32 i = 0; i < entry.len; i++ {
        if *(entry.data + i) == '=' { eq = i; break; }
    }
    if eq < 0 { return; }
    str name;
    name.data = entry.data;
    name.len = eq;
    str val;
    val.data = entry.data + eq + 1;
    val.len = entry.len - eq - 1;
    u32 key = atom_intern(&vm.atoms, name);
    Value vs = new_str(vm, val);
    props_set_desc(&env.props, key, vs, PROP_DEFAULT);
}

when os(windows) {
    private str os_platform_name() { return "win32"; }
    private extern "kernel32.dll" u32 GetCurrentProcessId();
    private extern "kernel32.dll" u32 GetCurrentDirectoryA(u32 len, u8* buf);
    private extern "kernel32.dll" u8* GetEnvironmentStringsA();
    private extern "kernel32.dll" i32 FreeEnvironmentStringsA(u8* p);
    private extern "msvcrt.dll" i32 _isatty(i32 fd);

    private bool os_isatty(i32 fd) { return _isatty(fd) != 0; }
    private i32 os_pid() { return cast(i32, GetCurrentProcessId()); }

    private Value os_cwd_str(VM* vm) {
        u8[4096] buf;
        u32 n = GetCurrentDirectoryA(4096, &buf[0]);
        str s;
        s.data = &buf[0];
        s.len = cast(i32, n);
        return new_str(vm, s);
    }

    private void os_env_install(VM* vm, JsObject* env) {
        u8* block = GetEnvironmentStringsA();
        if block == null { return; }
        u8* p = block;
        while *p != 0 {
            u8* start = p;
            while *p != 0 { p++; }
            // Windows env is case-insensitive; Node exposes it that way.
            // Uppercase the NAME (ASCII) in the owned block so the common
            // `process.env.PATH` lookup resolves the stored "Path" key.
            for u8* q = start; q < p && *q != '='; q++ {
                u8 ch = *q;
                if ch >= 'a' && ch <= 'z' { *q = cast(u8, ch - 32); }
            }
            str entry;
            entry.data = start;
            entry.len = cast(i32, p - start);
            env_add(vm, env, entry);
            p++;
        }
        ignore FreeEnvironmentStringsA(block);
    }
}
else when os(wasm) {
    // Sandbox: no process identity, no cwd, no environment.
    private str os_platform_name() { return "wasm"; }
    private bool os_isatty(i32 fd) { return false; }
    private i32 os_pid() { return 0; }
    private Value os_cwd_str(VM* vm) { return new_str(vm, "/"); }
    private void os_env_install(VM* vm, JsObject* env) { }
}
else when os(macos) || os(ios) || os(linux) || os(android) {
    when os(macos) || os(ios) {
        private str os_platform_name() { return "darwin"; }
        private extern "libSystem.B.dylib" i32 getpid();
        private extern "libSystem.B.dylib" u8* getcwd(u8* buf, u64 size);
        private extern "libSystem.B.dylib" u8*** _NSGetEnviron();
        private extern "libSystem.B.dylib" i32 isatty(i32 fd);
        private u8** os_environ() { return *_NSGetEnviron(); }
    }
    else when os(android) {
        private str os_platform_name() { return "android"; }
        private extern "libc.so" i32 getpid();
        private extern "libc.so" u8* getcwd(u8* buf, u64 size);
        private extern "libc.so" u8** environ;
        private extern "libc.so" i32 isatty(i32 fd);
        private u8** os_environ() { return environ; }
    }
    else {
        private str os_platform_name() { return "linux"; }
        private extern "libc.so.6" i32 getpid();
        private extern "libc.so.6" u8* getcwd(u8* buf, u64 size);
        private extern "libc.so.6" u8** environ;
        private extern "libc.so.6" i32 isatty(i32 fd);
        private u8** os_environ() { return environ; }
    }

    private bool os_isatty(i32 fd) { return isatty(fd) != 0; }
    private i32 os_pid() { return getpid(); }

    private Value os_cwd_str(VM* vm) {
        u8[4096] buf;
        u8* r = getcwd(&buf[0], 4096);
        if r == null { return new_str(vm, ""); }
        return new_str(vm, str_from_cstr(&buf[0]));
    }

    private void os_env_install(VM* vm, JsObject* env) {
        u8** e = os_environ();
        if e == null { return; }
        while *e != null {
            env_add(vm, env, str_from_cstr(*e));
            e++;
        }
    }
}
else when os(uefi) {
    // One program, one address space and no environment to inherit.
    // Where it was started and whether its console is a terminal are
    // the embedder's to say (uefi_host.mc): without an answer the
    // directory is the root and nothing claims a TTY, so the colour
    // paths stay off.
    private str os_platform_name() { return "uefi"; }
    private bool os_isatty(i32 fd) { return uefi_isatty(fd); }
    private i32 os_pid() { return 0; }
    private Value os_cwd_str(VM* vm) {
        noinit u8[1024] buf;
        i32 n = uefi_cwd(&buf[0], 1024);
        if n <= 0 || n > 1024 { return new_str(vm, "/"); }
        str s;
        s.data = &buf[0];
        s.len = n;
        return new_str(vm, s);
    }
    private void os_env_install(VM* vm, JsObject* env) { }
}
else {
    // No arm for this target. Add a `when os(...)` arm above rather
    // than letting it fall back to another platform's syscalls.
    tsmc_unsupported_target__add_a_when_os_arm _unsupported_proc;
}

when arch(arm64) { private str os_arch_name() { return "arm64"; } }
else when arch(wasm32) { private str os_arch_name() { return "wasm32"; } }
else { private str os_arch_name() { return "x64"; } }

// Writes a string verbatim (no trailing newline) to stdout or stderr,
// substituting U+FFFD for lone surrogates the UTF-8 sink can't take.
private void proc_raw_write(VM* vm, Value sv, bool to_err) {
    str view = sview(sv);
    if wtf8_has_surrogate(view) {
        str_buf sb;
        str_buf_init(&sb);
        wtf8_sanitize_into(&sb, view);
        str clean = str_buf_to_str(&sb);
        if to_err { eprint("{}", clean); } else { print("{}", clean); }
        str_buf_free(&sb);
    } else {
        if to_err { eprint("{}", view); } else { print("{}", view); }
    }
}

// --- the terminal and standard input ----------------------------------------
//
// What process.stdin and the size on process.stdout are made of
// (node_stdin.mc). os_stdin_read gives the bytes that wait on standard
// input and does not wait itself: their count, 0 for none now, -1 at
// the end of input. os_tty_raw asks the terminal for the keys' bytes as
// they come. os_tty_size is its columns << 16 | its rows, 0 with none.
when os(windows) {
    private extern "kernel32.dll" i64 GetStdHandle(u32 which);
    private extern "kernel32.dll" u32 GetFileType(i64 h);
    private extern "kernel32.dll" i32 PeekNamedPipe(i64 h, void* buf, u32 n, u32* got, u32* avail, u32* left);
    private extern "kernel32.dll" i32 ReadFile(i64 h, u8* buf, u32 n, u32* got, void* ov);
    private extern "kernel32.dll" i32 GetConsoleScreenBufferInfo(i64 h, u8* info);
    private extern "kernel32.dll" i32 GetConsoleMode(i64 h, u32* mode);
    private extern "kernel32.dll" i32 SetConsoleMode(i64 h, u32 mode);
    private extern "kernel32.dll" i32 GetNumberOfConsoleInputEvents(i64 h, u32* n);
    private extern "kernel32.dll" i32 PeekConsoleInputW(i64 h, u8* recs, u32 n, u32* got);
    private extern "kernel32.dll" i32 ReadConsoleInputW(i64 h, u8* recs, u32 n, u32* got);
    private extern "kernel32.dll" i32 ReadConsoleW(i64 h, u16* buf, u32 n, u32* got, void* ctl);
    private extern "kernel32.dll" u32 GetConsoleOutputCP();
    private extern "kernel32.dll" i32 SetConsoleOutputCP(u32 cp);

    private const u32 CON_STDIN = 0xFFFFFFF6;
    private const u32 CON_STDOUT = 0xFFFFFFF5;
    private const u32 CON_STDERR = 0xFFFFFFF4;
    private const i32 CON_REC = 20;               // an INPUT_RECORD's bytes

    // The console's modes and code page as the program found them, put
    // back at its end (tsmc_console_restore).
    private bool con_in_saved = false;
    private u32 con_in_mode = 0;
    private bool con_out_saved = false;
    private u32 con_out_mode = 0;
    private bool con_err_saved = false;
    private u32 con_err_mode = 0;
    private u32 con_out_cp = 0;
    private bool con_raw = false;
    private u32 con_high = 0;                     // a high surrogate waiting for its low half
    private u8[256] con_left;                     // the bytes of keys read that a read had no room for
    private i32 con_left_n = 0;

    private i32 con_utf8(u32 cp, u8* out) {
        if cp < 0x80 { *out = cast(u8, cp); return 1; }
        if cp < 0x800 { *out = cast(u8, 0xC0 | (cp >> 6)); *(out + 1) = cast(u8, 0x80 | (cp & 0x3F)); return 2; }
        if cp < 0x10000 {
            *out = cast(u8, 0xE0 | (cp >> 12)); *(out + 1) = cast(u8, 0x80 | ((cp >> 6) & 0x3F));
            *(out + 2) = cast(u8, 0x80 | (cp & 0x3F)); return 3;
        }
        *out = cast(u8, 0xF0 | (cp >> 18)); *(out + 1) = cast(u8, 0x80 | ((cp >> 12) & 0x3F));
        *(out + 2) = cast(u8, 0x80 | ((cp >> 6) & 0x3F)); *(out + 3) = cast(u8, 0x80 | (cp & 0x3F)); return 4;
    }

    // UTF-16 to UTF-8; the bytes written.
    private i32 con_utf16_to_utf8(u16* w, i32 n, u8* out) {
        i32 o = 0;
        for i32 i = 0; i < n; i++ {
            u32 c = cast(u32, *(w + i));
            if c >= 0xD800 && c <= 0xDBFF && i + 1 < n {
                u32 lo = cast(u32, *(w + i + 1));
                if lo >= 0xDC00 && lo <= 0xDFFF { c = 0x10000 + ((c - 0xD800) << 10) + (lo - 0xDC00); i++; }
            }
            o += con_utf8(c, out + o);
        }
        return o;
    }

    // A key event as the bytes a terminal sends for it: the character it
    // types, or for the keys that type none the sequence a terminal
    // sends (the arrows, Home, End, Insert, Delete, Page Up and Down),
    // with the modifiers held as a terminal says them. Up to 16 bytes.
    private i32 con_key_bytes(u8* rec, u8* out) {
        if (cast(u32, *rec) | (cast(u32, *(rec + 1)) << 8)) != 1 { return 0; }     // KEY_EVENT
        if *(rec + 4) == 0 && *(rec + 5) == 0 { return 0; }                         // a key coming up
        u32 vk = cast(u32, *(rec + 10)) | (cast(u32, *(rec + 11)) << 8);
        u32 ch = cast(u32, *(rec + 14)) | (cast(u32, *(rec + 15)) << 8);
        u32 st = cast(u32, *(rec + 16)) | (cast(u32, *(rec + 17)) << 8);
        if ch != 0 {
            if ch >= 0xD800 && ch <= 0xDBFF { con_high = ch; return 0; }
            if ch >= 0xDC00 && ch <= 0xDFFF {
                if con_high == 0 { return 0; }
                ch = 0x10000 + ((con_high - 0xD800) << 10) + (ch - 0xDC00);
            }
            con_high = 0;
            return con_utf8(ch, out);
        }
        u8 fin = 0;
        u32 num = 0;
        if vk == 0x26 { fin = 'A'; } else if vk == 0x28 { fin = 'B'; }
        else if vk == 0x27 { fin = 'C'; } else if vk == 0x25 { fin = 'D'; }
        else if vk == 0x24 { fin = 'H'; } else if vk == 0x23 { fin = 'F'; }
        else if vk == 0x2D { num = 2; } else if vk == 0x2E { num = 3; }
        else if vk == 0x21 { num = 5; } else if vk == 0x22 { num = 6; }
        else { return 0; }
        u32 mods = 1;
        if (st & 0x10) != 0 { mods += 1; }          // Shift
        if (st & 0x03) != 0 { mods += 2; }          // Alt
        if (st & 0x0C) != 0 { mods += 4; }          // Ctrl
        i32 n = 0;
        *(out + n) = 27; n++;
        *(out + n) = '['; n++;
        if num != 0 { *(out + n) = cast(u8, '0' + num); n++; }
        else if mods > 1 { *(out + n) = '1'; n++; }
        if mods > 1 { *(out + n) = ';'; n++; *(out + n) = cast(u8, '0' + mods); n++; }
        *(out + n) = num != 0 ? '~' : fin; n++;
        return n;
    }

    // Raw: the keys that wait, as bytes, without waiting for more.
    private i32 con_read_raw(i64 h, u8* buf, i32 cap) {
        i32 got = 0;
        while con_left_n > 0 && got < cap {
            *(buf + got) = con_left[0];
            got++;
            for i32 k = 1; k < con_left_n; k++ { con_left[k - 1] = con_left[k]; }
            con_left_n--;
        }
        noinit u8[640] recs;                       // 32 records
        noinit u8[16] one;
        while got < cap {
            u32 n = 0;
            if GetNumberOfConsoleInputEvents(h, &n) == 0 || n == 0 { break; }
            u32 r = 0;
            if ReadConsoleInputW(h, &recs[0], n < 32 ? n : 32, &r) == 0 || r == 0 { break; }
            for u32 i = 0; i < r; i++ {
                i32 k = con_key_bytes(&recs[cast(i32, i) * CON_REC], &one[0]);
                for i32 j = 0; j < k; j++ {
                    if got < cap { *(buf + got) = one[j]; got++; }
                    else if con_left_n < 256 { con_left[con_left_n] = one[j]; con_left_n++; }
                }
            }
        }
        return got;
    }

    // Not raw: a line once Enter is among what waits. The console gives
    // it whole, edited as it was typed; it shows the line as it reads it,
    // so what is typed appears at Enter.
    private i32 con_read_line(i64 h, u8* buf, i32 cap) {
        u32 n = 0;
        if GetNumberOfConsoleInputEvents(h, &n) == 0 || n == 0 { return 0; }
        noinit u8[2560] recs;                      // 128 records
        u32 r = 0;
        if PeekConsoleInputW(h, &recs[0], n < 128 ? n : 128, &r) == 0 { return 0; }
        bool enter = false;
        for u32 i = 0; i < r && !enter; i++ {
            u8* rec = &recs[cast(i32, i) * CON_REC];
            enter = *rec == 1 && *(rec + 1) == 0 && *(rec + 4) != 0 && *(rec + 14) == 13 && *(rec + 15) == 0;
        }
        if !enter { return 0; }
        noinit u16[1024] w;
        u32 want = cast(u32, cap / 4 < 1024 ? cap / 4 : 1024);
        u32 got = 0;
        if ReadConsoleW(h, &w[0], want, &got, null) == 0 { return 0 - 1; }
        if got == 0 { return 0 - 1; }
        // Ctrl+Z at a line's start is the end of input, as on Windows
        if got >= 1 && w[0] == 26 { return 0 - 1; }
        return con_utf16_to_utf8(&w[0], cast(i32, got), buf);
    }

    // A pipe is read as far as it has bytes, a file to its end, a
    // console as its key events (con_read_raw, con_read_line).
    private i32 os_stdin_read(u8* buf, i32 cap) {
        i64 h = GetStdHandle(CON_STDIN);
        if h == 0 || h == 0 - 1 { return 0 - 1; }
        u32 kind = GetFileType(h);
        u32 got = 0;
        if kind == 2 {                              // a character device: a console, or NUL
            u32 mode = 0;
            if GetConsoleMode(h, &mode) == 0 { return 0 - 1; }
            return con_raw ? con_read_raw(h, buf, cap) : con_read_line(h, buf, cap);
        }
        if kind == 3 {                              // a pipe
            u32 avail = 0;
            if PeekNamedPipe(h, null, 0, null, &avail, null) == 0 { return 0 - 1; }   // its writer is gone
            if avail == 0 { return 0; }
            u32 want = avail < cast(u32, cap) ? avail : cast(u32, cap);
            if ReadFile(h, buf, want, &got, null) == 0 || got == 0 { return 0 - 1; }
            return cast(i32, got);
        }
        if kind == 1 {                              // a file
            if ReadFile(h, buf, cast(u32, cap), &got, null) == 0 || got == 0 { return 0 - 1; }
            return cast(i32, got);
        }
        return 0;
    }

    // Raw: no line editing, no echo and Ctrl+C a key, the keys read as
    // events (con_key_bytes). Off: the console as it was found.
    private bool os_tty_raw(bool on) {
        i64 h = GetStdHandle(CON_STDIN);
        u32 mode = 0;
        if h == 0 || h == 0 - 1 || GetConsoleMode(h, &mode) == 0 { return false; }
        if !con_in_saved { con_in_mode = mode; con_in_saved = true; }
        // line input, echo, processed input, and the console's own
        // translation of keys to terminal sequences, which is done here
        u32 want = on ? con_in_mode & ~cast(u32, 0x0207) : con_in_mode;
        if SetConsoleMode(h, want) == 0 { return false; }
        con_raw = on;
        return true;
    }

    // The console's handling of display attributes and UTF-8 for what is
    // written, on for the run.
    private void con_setup() {
        i64 h = GetStdHandle(CON_STDOUT);
        u32 mode = 0;
        if h != 0 && h != 0 - 1 && GetConsoleMode(h, &mode) != 0 {
            con_out_mode = mode;
            con_out_saved = true;
            ignore SetConsoleMode(h, mode | 0x0005);   // processed output, terminal sequences
        }
        i64 e = GetStdHandle(CON_STDERR);
        if e != 0 && e != 0 - 1 && GetConsoleMode(e, &mode) != 0 {
            con_err_mode = mode;
            con_err_saved = true;
            ignore SetConsoleMode(e, mode | 0x0005);
        }
        if con_out_saved || con_err_saved {
            con_out_cp = GetConsoleOutputCP();
            ignore SetConsoleOutputCP(65001);
        }
    }

    private void con_restore() {
        if con_in_saved { ignore SetConsoleMode(GetStdHandle(CON_STDIN), con_in_mode); con_raw = false; }
        // stderr first: where the two are one screen buffer, stdout's
        // mode is the one found first
        if con_err_saved { ignore SetConsoleMode(GetStdHandle(CON_STDERR), con_err_mode); }
        if con_out_saved { ignore SetConsoleMode(GetStdHandle(CON_STDOUT), con_out_mode); }
        if (con_out_saved || con_err_saved) && con_out_cp != 0 { ignore SetConsoleOutputCP(con_out_cp); }
    }

    private i64 os_tty_size() {
        // CONSOLE_SCREEN_BUFFER_INFO: the window's left, top, right and
        // bottom are four 16-bit words from offset 10.
        noinit u8[32] info;
        i64 h = GetStdHandle(0xFFFFFFF5);          // STD_OUTPUT_HANDLE
        if h == 0 || h == 0 - 1 || GetConsoleScreenBufferInfo(h, &info[0]) == 0 { return 0; }
        i64 left = cast(i64, info[10]) | (cast(i64, info[11]) << 8);
        i64 top = cast(i64, info[12]) | (cast(i64, info[13]) << 8);
        i64 right = cast(i64, info[14]) | (cast(i64, info[15]) << 8);
        i64 bottom = cast(i64, info[16]) | (cast(i64, info[17]) << 8);
        i64 cols = right - left + 1;
        i64 rows = bottom - top + 1;
        if cols <= 0 || rows <= 0 || cols > 65535 || rows > 65535 { return 0; }
        return (cols << 16) | rows;
    }
}
else when os(uefi) {
    // The embedder says how much waits, and a read of that much does
    // not wait (uefi_host.mc).
    private i32 os_stdin_read(u8* buf, i32 cap) {
        i32 n = uefi_stdin_pending();
        if n < 0 { return 0 - 1; }
        if n == 0 { return 0; }
        i32 got = read(stdin(), buf, n < cap ? n : cap);
        return got > 0 ? got : 0 - 1;
    }
    private bool os_tty_raw(bool on) { return uefi_tty_raw(on); }
    private i64 os_tty_size() { return uefi_tty_size(); }
}
else {
    // Not read on this target yet: standard input is at its end.
    private i32 os_stdin_read(u8* buf, i32 cap) { return 0 - 1; }
    private bool os_tty_raw(bool on) { return false; }
    private i64 os_tty_size() { return 0; }
}

// The console for a run: on Windows the handling of display attributes
// and UTF-8 for output is switched on at the start and the console put
// back as it was found at the end, raw mode included. Nothing elsewhere.
void tsmc_console_setup() {
    when os(windows) { con_setup(); }
}
void tsmc_console_restore() {
    when os(windows) { con_restore(); }
}

// __tty_read(): a Buffer of what waits, null for nothing now, 0 at the end.
private Value nat_tty_read(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    noinit u8[4096] buf;
    i32 n = os_stdin_read(&buf[0], 4096);
    if n > 0 { return buf_from_bytes(vm, &buf[0], n); }
    if n == 0 { return value_null(); }
    return value_int(0);
}

private Value nat_tty_raw(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return value_bool(os_tty_raw(js_truthy(arg_at(args, argc, 0))));
}

private Value nat_tty_isatty(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return value_bool(os_isatty(to_int_arg(arg_at(args, argc, 0))));
}

// process.stdout.columns and .rows: the terminal's size as it is now.
private Value nat_stdout_columns(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    i64 s = os_tty_size();
    return s == 0 ? value_undefined() : value_int(cast(i32, s >> 16));
}
private Value nat_stdout_rows(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    i64 s = os_tty_size();
    return s == 0 ? value_undefined() : value_int(cast(i32, s & 0xFFFF));
}

// process.stdin is built on first mention, by the loader the module
// layer names: the stream is JavaScript (node_stdin.mc).
type StdinLoader = fn(VM*): Value;
StdinLoader g_process_stdin_loader = null;
private Value nat_process_stdin(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    if g_process_stdin_loader == null { return value_undefined(); }
    return g_process_stdin_loader(as_vm(vmp));
}

// A stream object's listeners: process.stdout and process.stderr take
// them as process does ('resize', 'drain', 'error').
private void def_emitter_methods(VM* vm, JsObject* o) {
    def_method(vm, o, "on", &nat_ee_on);
    def_method(vm, o, "addListener", &nat_ee_on);
    def_method(vm, o, "once", &nat_ee_once);
    def_method(vm, o, "off", &nat_ee_off);
    def_method(vm, o, "removeListener", &nat_ee_off);
    def_method(vm, o, "removeAllListeners", &nat_ee_remove_all);
    def_method(vm, o, "emit", &nat_ee_emit);
    def_method(vm, o, "listeners", &nat_ee_listeners);
    def_method(vm, o, "listenerCount", &nat_ee_listener_count);
}

private Value nat_process_stdout_write(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value s = js_to_string_value(vm, arg_at(args, argc, 0));
    vm_push(vm, s);
    proc_raw_write(vm, s, false);
    vm_pop(vm);
    return value_bool(true);
}

private Value nat_process_stderr_write(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value s = js_to_string_value(vm, arg_at(args, argc, 0));
    vm_push(vm, s);
    proc_raw_write(vm, s, true);
    vm_pop(vm);
    return value_bool(true);
}

// Seconds since this process started, as node reports it.
// Seconds this process has been running, not seconds the machine has: the
// monotonic counter starts wherever the platform starts it.
private Value nat_process_uptime(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    u64 now = vm_clock_ns();
    u64 since = now > vm.start_ns ? now - vm.start_ns : 0;
    return value_number(cast(f64, since) / 1000000000.0);
}

// [milliseconds the event loop has run, milliseconds of them spent
// waiting], for performance.eventLoopUtilization; [0, 0] before it runs.
private Value nat_process_loop_times(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    f64 ran = 0.0;
    f64 idle = 0.0;
    if vm.loop_start_ns != 0 {
        ran = cast(f64, vm_clock_ns() - vm.loop_start_ns) / 1000000.0;
        idle = cast(f64, vm.loop_idle_ns) / 1000000.0;
    }
    JsObject* a = js_new_array(&vm.heap, vm.array_proto);
    js_array_set(a, 0, value_number(ran));
    js_array_set(a, 1, value_number(idle));
    return value_cell(&a.head);
}

// Heap figures from the collector. rss and external have no counterpart here,
// so they report the heap total rather than inventing a number.
private Value nat_process_memory(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* o = js_new_object(&vm.heap, vm.object_proto);
    vm_push(vm, value_cell(&o.head));
    f64 used = cast(f64, vm.heap.bytes_live);
    def_value_enum(vm, o, "rss", value_number(used));
    def_value_enum(vm, o, "heapTotal", value_number(used));
    def_value_enum(vm, o, "heapUsed", value_number(used));
    def_value_enum(vm, o, "external", value_number(0.0));
    def_value_enum(vm, o, "arrayBuffers", value_number(0.0));
    Value r = value_cell(&o.head);
    vm_pop(vm);
    return r;
}

private Value nat_process_cwd(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return os_cwd_str(as_vm(vmp));
}

private Value nat_process_exit(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 code = 0;
    Value c = arg_at(args, argc, 0);
    if !value_is_undefined(c) { code = to_int_arg(c); }
    else {
        // no argument: whatever process.exitCode was left at
        Value ec;
        if vm_get_prop_value(vm, thisv, bi_atom(vm, "exitCode"), &ec) && value_is_number(ec) {
            code = cast(i32, js_to_number(ec));
        }
    }
    // 'exit' still runs, though nothing scheduled from it will
    ignore vm_process_emit(vm, "exit", value_int(code), value_undefined(), 1);
    if vm.prof != null { prof_report(vm.prof, vm.heap.n_collections); }
    tsmc_console_restore();
    exit(code);
    return value_undefined();
}

// process.emitWarning(warning[, type[, code]]) or (warning, options).
private Value nat_process_emit_warning(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 rm = gc_root_mark(&vm.heap);
    Value w = arg_at(args, argc, 0);
    Value opt = arg_at(args, argc, 1);
    str type = "Warning";
    Value codev = value_undefined();
    if value_is_string(opt) { type = sview(opt); }
    else if value_is_object(opt) {
        Value tv;
        if vm_get_prop_value(vm, opt, bi_atom(vm, "type"), &tv) && value_is_string(tv) {
            type = sview(tv);
        }
        ignore vm_get_prop_value(vm, opt, bi_atom(vm, "code"), &codev);
    }
    if value_is_string(arg_at(args, argc, 2)) { codev = arg_at(args, argc, 2); }
    Value err = w;
    if !value_is_object(w) {
        Value msgv = js_to_string_value(vm, w);
        gc_root(&vm.heap, msgv);
        err = vm_make_error(vm, ERR_ERROR, sview(msgv));
        gc_root(&vm.heap, err);
        props_set_desc(&value_as_object(err).props, vm_atom(vm, "name"),
            new_str(vm, type), PROP_WRITABLE | PROP_CONFIGURABLE);
    }
    gc_root(&vm.heap, err);
    if value_is_object(err) && !value_is_undefined(codev) {
        props_set_desc(&value_as_object(err).props, bi_atom(vm, "code"), codev,
            PROP_WRITABLE | PROP_CONFIGURABLE);
    }
    // node hands a warning out on the next tick rather than inline, so a
    // listener installed in the same block still hears it
    JsNative* job = js_new_native(&vm.heap, &nat_warning_deliver, "emitWarning");
    gc_barrier(&job.head, err);
    job.env0 = err;
    gc_barrier(&job.head, codev);
    job.env1 = codev;
    gc_root(&vm.heap, value_cell(&job.head));
    Value p = vm_promise_new(vm);
    gc_root(&vm.heap, p);
    vm_promise_settle(vm, p, value_undefined(), false);
    ignore vm_promise_then(vm, p, value_cell(&job.head), value_undefined());
    gc_root_reset(&vm.heap, rm);
    return value_undefined();
}

// The warning itself, once that tick comes round.
private Value nat_warning_deliver(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsNative* me = value_as_native(callee);
    Value err = me.env0;
    Value codev = me.env1;
    ignore codev;
    ignore vm_process_emit(vm, "warning", err, value_undefined(), 1);
    return value_undefined();
}

// The default warning listener, installed at startup. node prints through one
// too, which is why removeAllListeners('warning') silences it there.
private Value nat_warning_print(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value w = arg_at(args, argc, 0);
    Value nv;
    Value mv;
    Value cv;
    ignore vm_get_prop_value(vm, w, vm_atom(vm, "name"), &nv);
    ignore vm_get_prop_value(vm, w, vm_atom(vm, "message"), &mv);
    ignore vm_get_prop_value(vm, w, bi_atom(vm, "code"), &cv);
    eprint("(tsmc:{}) ", os_pid());
    if value_is_string(cv) { eprint("[{}] ", sview(cv)); }
    eprint("{}: {}\n", value_is_string(nv) ? sview(nv) : "Warning",
        value_is_string(mv) ? sview(mv) : "");
    return value_undefined();
}

private Value nat_process_next_tick(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value cb = arg_at(args, argc, 0);
    if !value_is_callable(cb) {
        vm_throw_error(vm, ERR_TYPE, "callback is not a function");
        return value_undefined();
    }
    Value scheduled = cb;
    i32 rm = gc_root_mark(&vm.heap);
    if argc > 1 {
        // bind the extra args: cb.bind(undefined, ...rest)
        Value* ba = alloc<Value>(argc);
        *(ba) = value_undefined();
        for i32 i = 1; i < argc; i++ { *(ba + i) = *(args + i); }
        scheduled = nat_fn_bind(vmp, value_undefined(), cb, ba, argc);
        free(ba);
    }
    gc_root(&vm.heap, scheduled);
    // schedule via an already-resolved promise reaction
    Value p = vm_promise_new(vm);
    gc_root(&vm.heap, p);
    vm_promise_settle(vm, p, value_undefined(), false);
    ignore vm_promise_then(vm, p, scheduled, value_undefined());
    gc_root_reset(&vm.heap, rm);
    return value_undefined();
}

private Value nat_process_hrtime(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    u64 now = os_mono_ns();
    u64 prev_total = 0;
    Value pv = arg_at(args, argc, 0);
    if value_is_array(pv) {
        JsObject* pa = value_as_object(pv);
        u64 ps = cast(u64, cast(i64, js_to_number(js_array_get(pa, 0))));
        u64 pn = cast(u64, cast(i64, js_to_number(js_array_get(pa, 1))));
        prev_total = ps * 1000000000 + pn;
    }
    u64 diff = now - prev_total;
    JsObject* arr = js_new_array(&vm.heap, vm.array_proto);
    vm_push(vm, value_cell(&arr.head));
    js_array_set(arr, 0, value_number(cast(f64, diff / 1000000000)));
    js_array_set(arr, 1, value_number(cast(f64, diff % 1000000000)));
    vm_pop(vm);
    return value_cell(&arr.head);
}

private Value nat_process_hrtime_bigint(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    u64 now = os_mono_ns();
    BigNum bn = bn_from_i64(cast(i64, now));
    GcBigInt* g = js_new_bigint(&vm.heap, bn);
    bn_free(&bn);
    return value_cell(&g.head);
}

private void process_install(VM* vm) {
    JsObject* proc = js_new_object(&vm.heap, vm.object_proto);
    // set as a global first so it is a GC root while we build its children
    vm_set_global(vm, "process", value_cell(&proc.head));

    // argv: [execPath, script, ...userArgs], mirroring Node's shape.
    JsObject* argv = js_new_array(&vm.heap, vm.array_proto);
    def_value_enum(vm, proc, "argv", value_cell(&argv.head));
    i32 ac = get_argc();
    js_array_set(argv, 0, new_str(vm, str_from_cstr(get_arg(0))));
    i32 src = 1;
    // skip interpreter flags (only --gc-stress can reach a running script)
    while src < ac {
        str a = str_from_cstr(get_arg(src));
        if a.len >= 2 && *(a.data) == '-' && *(a.data + 1) == '-' { src++; continue; }
        break;
    }
    i32 dst = 1;
    while src < ac {
        js_array_set(argv, dst, new_str(vm, str_from_cstr(get_arg(src))));
        dst++;
        src++;
    }
    def_value_enum(vm, proc, "argv0", new_str(vm, str_from_cstr(get_arg(0))));

    // env: a snapshot object of the real environment.
    JsObject* env = js_new_object(&vm.heap, vm.object_proto);
    def_value_enum(vm, proc, "env", value_cell(&env.head));
    os_env_install(vm, env);

    def_value_enum(vm, proc, "platform", new_str(vm, os_platform_name()));
    def_value_enum(vm, proc, "arch", new_str(vm, os_arch_name()));
    def_value_enum(vm, proc, "pid", value_number(cast(f64, os_pid())));
    def_value_enum(vm, proc, "version", new_str(vm, "v22.0.0"));

    JsObject* vers = js_new_object(&vm.heap, vm.object_proto);
    def_value_enum(vm, proc, "versions", value_cell(&vers.head));
    def_value_enum(vm, vers, "node", new_str(vm, "22.0.0"));
    def_value_enum(vm, vers, "tsmc", new_str(vm, "0.1.0-dev"));

    // isTTY is present (true) only for a real terminal, matching Node,
    // which leaves it undefined when the stream is piped or redirected.
    JsObject* out = js_new_object(&vm.heap, vm.object_proto);
    def_value_enum(vm, proc, "stdout", value_cell(&out.head));
    def_method(vm, out, "write", &nat_process_stdout_write);
    def_emitter_methods(vm, out);
    if os_isatty(1) {
        def_value_enum(vm, out, "isTTY", value_bool(true));
        def_accessor(vm, out, "columns", &nat_stdout_columns);
        def_accessor(vm, out, "rows", &nat_stdout_rows);
    }

    JsObject* errobj = js_new_object(&vm.heap, vm.object_proto);
    def_value_enum(vm, proc, "stderr", value_cell(&errobj.head));
    def_method(vm, errobj, "write", &nat_process_stderr_write);
    def_emitter_methods(vm, errobj);
    if os_isatty(2) {
        def_value_enum(vm, errobj, "isTTY", value_bool(true));
        def_accessor(vm, errobj, "columns", &nat_stdout_columns);
        def_accessor(vm, errobj, "rows", &nat_stdout_rows);
    }
    def_accessor(vm, proc, "stdin", &nat_process_stdin);

    def_method(vm, proc, "cwd", &nat_process_cwd);
    def_method(vm, proc, "uptime", &nat_process_uptime);
    def_method(vm, proc, "_loopTimes", &nat_process_loop_times);
    def_method(vm, proc, "memoryUsage", &nat_process_memory);
    def_method(vm, proc, "exit", &nat_process_exit);
    def_method(vm, proc, "emitWarning", &nat_process_emit_warning);
    // process is an EventEmitter: 'exit', 'beforeExit', 'uncaughtException',
    // 'unhandledRejection' and 'warning' are all emitted on it
    def_method(vm, proc, "on", &nat_ee_on);
    def_method(vm, proc, "addListener", &nat_ee_on);
    def_method(vm, proc, "once", &nat_ee_once);
    def_method(vm, proc, "off", &nat_ee_off);
    def_method(vm, proc, "removeListener", &nat_ee_off);
    def_method(vm, proc, "removeAllListeners", &nat_ee_remove_all);
    def_method(vm, proc, "emit", &nat_ee_emit);
    def_method(vm, proc, "listeners", &nat_ee_listeners);
    def_method(vm, proc, "listenerCount", &nat_ee_listener_count);
    def_method(vm, proc, "eventNames", &nat_ee_event_names);
    def_method(vm, proc, "prependListener", &nat_ee_prepend);
    def_method(vm, proc, "prependOnceListener", &nat_ee_prepend_once);
    def_method(vm, proc, "setMaxListeners", &nat_ee_set_max);
    def_method(vm, proc, "getMaxListeners", &nat_ee_get_max);
    JsNative* wprint = js_new_native(&vm.heap, &nat_warning_print, "warningPrinter");
    vm_push(vm, value_cell(&wprint.head));
    Value[2] wargs = { new_str(vm, "warning"), value_cell(&wprint.head) };
    ignore ee_add(vm, value_cell(&proc.head), &wargs[0], 2, value_cell(&wprint.head), false);
    vm_pop(vm);
    def_method(vm, proc, "nextTick", &nat_process_next_tick);

    // hrtime(prev?) -> [s, ns]; hrtime.bigint() -> nanoseconds
    JsNative* hr = js_new_native(&vm.heap, &nat_process_hrtime, "hrtime");
    props_set_desc(&proc.props, bi_atom(vm, "hrtime"), value_cell(&hr.head), PROP_DEFAULT);
    JsNative* hrb = js_new_native(&vm.heap, &nat_process_hrtime_bigint, "bigint");
    props_set_desc(&hr.props, bi_atom(vm, "bigint"), value_cell(&hrb.head), PROP_DEFAULT);
}

// --- ArrayBuffer / TypedArray / DataView ------------------------------------
//
// An ArrayBuffer owns a GcBytes cell (raw storage). Typed arrays and
// DataViews are views: they hold the same GcBytes in elems[0] (so the GC
// keeps it alive) plus hidden layout props (%taoff/%talen/%takind) and
// visible descriptor props (buffer/byteOffset/byteLength/length). Element
// access goes through vm_ta_get / vm_ta_set from the index opcodes.

private bool is_arraybuffer(VM* vm, Value v) {
    return value_is_object(v) && value_as_object(v).proto == vm.arraybuffer_proto;
}

private bool is_dataview(VM* vm, Value v) {
    return value_is_object(v) && value_as_object(v).proto == vm.dataview_proto;
}

// The layout of a view lives in its own fields; a DataView is a plain
// object and keeps it in the hidden properties.
private i32 ta_len(VM* vm, JsObject* o) {
    if (o.obj_flags & OBJF_TYPEDARRAY) != 0 { return cast(JsTypedArray*, o).ta_len; }
    Value* p = props_get(&o.props, vm.atom_ta_len);
    return p == null ? 0 : value_as_int(*p);
}

private i32 ta_off(VM* vm, JsObject* o) {
    if (o.obj_flags & OBJF_TYPEDARRAY) != 0 { return cast(JsTypedArray*, o).ta_off; }
    Value* p = props_get(&o.props, vm.atom_ta_off);
    return p == null ? 0 : value_as_int(*p);
}

private i32 ta_kind(VM* vm, JsObject* o) {
    if (o.obj_flags & OBJF_TYPEDARRAY) != 0 { return cast(JsTypedArray*, o).ta_kind; }
    Value* p = props_get(&o.props, vm.atom_ta_kind);
    return p == null ? 0 : value_as_int(*p);
}

private i32 ab_len(VM* vm, JsObject* ab) {
    return value_as_bytes(*(ab.elems)).len;
}

// Fetches the ArrayBuffer backing a view (stored in the hidden %tabuf prop;
// the public `buffer` property is a prototype getter over this).
private JsObject* ta_buffer(VM* vm, JsObject* o) {
    Value* p = props_get(&o.props, bi_atom(vm, "%tabuf"));
    return p == null ? null : value_as_object(*p);
}

// Allocates a fresh ArrayBuffer of nbytes zeroed bytes.
private JsObject* ab_new(VM* vm, i32 nbytes) {
    return ab_new_with(vm, nbytes, true);
}

// An ArrayBuffer whose bytes are zeroed, or (zeroed false) left for the
// caller to write in full before anything reads them.
private JsObject* ab_new_with(VM* vm, i32 nbytes, bool zeroed) {
    if nbytes < 0 { nbytes = 0; }
    JsObject* ab = js_new_object(&vm.heap, vm.arraybuffer_proto);
    vm_push(vm, value_cell(&ab.head));
    GcBytes* gb = zeroed ? js_new_bytes(&vm.heap, nbytes) : js_new_bytes_raw(&vm.heap, nbytes);
    vm_push(vm, value_cell(&gb.head));
    js_array_set(ab, 0, value_cell(&gb.head));   // elems[0] roots the bytes
    vm.sp -= 2;
    return ab;   // byteLength is a prototype getter over the bytes cell
}

// Builds a typed-array view of `kind` over `buffer` starting at byte
// offset `boff` with `len` elements, with the given prototype. Shares the
// buffer's byte storage.
private Value ta_make_as(VM* vm, i32 kind, JsObject* buffer, i32 boff, i32 len, JsObject* proto) {
    i32 rm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, value_cell(&buffer.head));
    JsTypedArray* tv = js_new_typed_array(&vm.heap, proto);
    JsObject* ta = cast(JsObject*, tv);
    gc_root(&vm.heap, value_cell(&ta.head));
    GcBytes* gb = value_as_bytes(*(buffer.elems));
    js_array_set(ta, 0, value_cell(&gb.head));
    // the layout, in fields; the one property is the ArrayBuffer object,
    // which the `buffer` getter hands out and which keeps it reachable
    tv.ta_off = boff;
    tv.ta_len = len;
    tv.ta_kind = kind;
    props_set_desc(&ta.props, bi_atom(vm, "%tabuf"), value_cell(&buffer.head), 0);
    gc_root_reset(&vm.heap, rm);
    return value_cell(&ta.head);
}

private Value ta_make(VM* vm, i32 kind, JsObject* buffer, i32 boff, i32 len) {
    return ta_make_as(vm, kind, buffer, boff, len, vm.ta_protos[kind]);
}

// Allocates a fresh buffer and a view of `kind` covering all of it.
private Value ta_alloc(VM* vm, i32 kind, i32 len) {
    if len < 0 { len = 0; }
    JsObject* ab = ab_new(vm, len * ta_elem_size(kind));
    vm_push(vm, value_cell(&ab.head));
    Value r = ta_make(vm, kind, ab, 0, len);
    vm_pop(vm);
    return r;
}

// The same, with the prototype of the view it derives from: what slice, map
// and filter hand back keeps the receiver's kind of object, so a Buffer's
// stays a Buffer.
private Value ta_alloc_like(VM* vm, JsObject* like, i32 len) {
    i32 kind = ta_kind(vm, like);
    if len < 0 { len = 0; }
    JsObject* ab = ab_new(vm, len * ta_elem_size(kind));
    vm_push(vm, value_cell(&ab.head));
    Value r = ta_make_as(vm, kind, ab, 0, len, like.proto);
    vm_pop(vm);
    return r;
}

// Well-formed UTF-8, by the decoder's rules: no overlong form, no
// surrogate, nothing past U+10FFFF. `fatal` rejects what this refuses.
private bool utf8_is_valid(u8* p, i32 n) {
    i32 i = 0;
    while i < n {
        i32 c = cast(i32, *(p + i));
        i32 need = 0;
        i32 cp = 0;
        if c < 0x80 { i++; continue; }
        else if (c & 0xE0) == 0xC0 { need = 1; cp = c & 0x1F; }
        else if (c & 0xF0) == 0xE0 { need = 2; cp = c & 0x0F; }
        else if (c & 0xF8) == 0xF0 { need = 3; cp = c & 0x07; }
        else { return false; }
        if i + need >= n { return false; }
        for i32 k = 1; k <= need; k++ {
            i32 cc = cast(i32, *(p + i + k));
            if (cc & 0xC0) != 0x80 { return false; }
            cp = (cp << 6) | (cc & 0x3F);
        }
        if need == 1 && cp < 0x80 { return false; }
        if need == 2 && cp < 0x800 { return false; }
        if need == 3 && cp < 0x10000 { return false; }
        if cp > 0x10FFFF { return false; }
        if cp >= 0xD800 && cp <= 0xDFFF { return false; }
        i = i + need + 1;
    }
    return true;
}

// --- Buffer -----------------------------------------------------------------
//
// Node's Buffer: a Uint8Array over an ArrayBuffer whose prototype is
// Buffer.prototype, which in turn chains to Uint8Array.prototype. Indexing,
// `.length`, iteration, `set` and `.buffer` are the typed array's; the Buffer
// methods (decode, encode, numeric reads/writes, slice as a view) live on
// Buffer.prototype. A few natives take a plain array of byte values in a
// Buffer's place, so the byte helpers below read either.

// the element kind of Uint8Array, see ta_kind_name
const i32 TA_KIND_U8 = 1;

const i32 ENC_UTF8 = 0;
const i32 ENC_HEX = 1;
const i32 ENC_BASE64 = 2;
const i32 ENC_BASE64URL = 3;
const i32 ENC_LATIN1 = 4;
const i32 ENC_ASCII = 5;
const i32 ENC_UTF16LE = 6;

private bool ci_eq(str a, str b) {
    if a.len != b.len { return false; }
    for i32 i = 0; i < a.len; i++ {
        u8 ca = *(a.data + i);
        u8 cb = *(b.data + i);
        if ca >= 'A' && ca <= 'Z' { ca = cast(u8, ca + 32); }
        if cb >= 'A' && cb <= 'Z' { cb = cast(u8, cb + 32); }
        if ca != cb { return false; }
    }
    return true;
}

// The encoding id for a name, or -1 when it names none.
private i32 buf_enc_id(str s) {
    if ci_eq(s, "utf8") || ci_eq(s, "utf-8") { return ENC_UTF8; }
    if ci_eq(s, "hex") { return ENC_HEX; }
    if ci_eq(s, "base64") { return ENC_BASE64; }
    if ci_eq(s, "base64url") { return ENC_BASE64URL; }
    if ci_eq(s, "latin1") || ci_eq(s, "binary") { return ENC_LATIN1; }
    if ci_eq(s, "ascii") { return ENC_ASCII; }
    if ci_eq(s, "utf16le") || ci_eq(s, "utf-16le") || ci_eq(s, "ucs2")
        || ci_eq(s, "ucs-2") { return ENC_UTF16LE; }
    return -1;
}

private i32 buf_parse_enc(Value v, i32 dflt) {
    if !value_is_string(v) { return dflt; }
    i32 id = buf_enc_id(sview(v));
    return id < 0 ? dflt : id;
}

// An unnamed encoding is a mistake in the caller, not something to fall back
// from: silently treating it as UTF-8 would corrupt the bytes.
private i32 buf_enc_arg(VM* vm, Value v, i32 dflt) {
    if !value_is_string(v) { return dflt; }
    i32 id = buf_enc_id(sview(v));
    if id < 0 {
        string m = format("Unknown encoding: {}", sview(v));
        vm_throw_error(vm, ERR_TYPE, m);
        free(m);
        return -1;
    }
    return id;
}

// A Buffer, any other typed array, or a plain array of byte values.
private bool is_bytes_like(Value v) {
    return value_is_object(v)
        && (value_as_object(v).obj_flags & (OBJF_ARRAY | OBJF_TYPEDARRAY)) != 0;
}

// The bytes a typed-array view covers: a pointer and the count, or null and
// zero for a view without storage.
private u8* ta_bytes(JsObject* o, i32* len) {
    JsTypedArray* t = cast(JsTypedArray*, o);
    if o.elen < 1 { *len = 0; return null; }
    *len = t.ta_len * ta_elem_size(t.ta_kind);
    GcBytes* gb = value_as_bytes(*(o.elems));
    return gb_data(gb) + t.ta_off;
}

// Length in bytes of a Buffer, typed array, or array of byte values.
private i32 buf_len(JsObject* o) {
    if (o.obj_flags & OBJF_TYPEDARRAY) != 0 {
        i32 n;
        ignore ta_bytes(o, &n);
        return n;
    }
    return o.elen;
}

// Byte 0-255 at index i (0 for holes / out of range).
private i32 buf_byte(JsObject* o, i32 i) {
    if (o.obj_flags & OBJF_TYPEDARRAY) != 0 {
        i32 n;
        u8* p = ta_bytes(o, &n);
        if p == null || i < 0 || i >= n { return 0; }
        return cast(i32, *(p + i));
    }
    Value v = js_array_get(o, i);
    if !value_is_number(v) { return 0; }
    return cast(i32, cast(i64, js_to_number(v))) & 0xFF;
}

// The bytes of a typed-array view with their count, or null (and the
// element count) for a plain array of numbers, which the callers then read
// one number at a time.
private u8* buf_ptr(JsObject* o, i32* n) {
    if (o.obj_flags & OBJF_TYPEDARRAY) != 0 { return ta_bytes(o, n); }
    *n = o.elen;
    return null;
}

// Stores the low byte of `by` at index i; out of range is ignored.
private void buf_set_byte(JsObject* o, i32 i, i32 by) {
    if (o.obj_flags & OBJF_TYPEDARRAY) != 0 {
        i32 n;
        u8* p = ta_bytes(o, &n);
        if p != null && i >= 0 && i < n { *(p + i) = cast(u8, by & 0xFF); }
        return;
    }
    js_array_set(o, i, value_number(cast(f64, by & 0xFF)));
}

// A zero-filled Buffer of `len` bytes over its own ArrayBuffer.
private JsObject* buf_new(VM* vm, i32 len) {
    return buf_new_with(vm, len, true);
}

// A Buffer of `len` bytes the caller fills in full before anything reads
// them: not zeroed first.
private JsObject* buf_new_raw(VM* vm, i32 len) {
    return buf_new_with(vm, len, false);
}

private JsObject* buf_new_with(VM* vm, i32 len, bool zeroed) {
    if len < 0 { len = 0; }
    JsObject* ab = ab_new_with(vm, len, zeroed);
    vm_push(vm, value_cell(&ab.head));
    Value r = ta_make_as(vm, TA_KIND_U8, ab, 0, len, vm.buffer_proto);
    vm_pop(vm);
    return value_as_object(r);
}

private Value buf_from_bytes(VM* vm, u8* data, i32 len) {
    JsObject* b = data != null ? buf_new_raw(vm, len) : buf_new(vm, len);
    i32 n;
    u8* p = ta_bytes(b, &n);
    if p != null && data != null && n > 0 { memcpy(p, data, cast(i64, n)); }
    return value_cell(&b.head);
}

// A Buffer view of `n` bytes of `b` from `start`, sharing its storage.
private Value buf_view(VM* vm, JsObject* b, i32 start, i32 n) {
    JsObject* ab = ta_buffer(vm, b);
    if ab == null || n < 0 { return value_cell(&buf_new(vm, 0).head); }
    return ta_make_as(vm, TA_KIND_U8, ab, ta_off(vm, b) + start, n, vm.buffer_proto);
}

private bool is_buffer(VM* vm, Value v) {
    if !value_is_object(v) { return false; }
    JsObject* o = value_as_object(v);
    return (o.obj_flags & OBJF_TYPEDARRAY) != 0 && o.proto == vm.buffer_proto;
}

// Normalizes a possibly-negative index to [0, len].
private i32 buf_clamp(i32 i, i32 len) {
    if i < 0 { i = len + i; }
    if i < 0 { i = 0; }
    if i > len { i = len; }
    return i;
}

// --- base64 / hex codecs ---

private void b64_emit(str_buf* sb, str alpha, u8 c62, u8 c63, i32 v) {
    if v == 62 { str_buf_add_byte(sb, c62); }
    else if v == 63 { str_buf_add_byte(sb, c63); }
    else { str_buf_add_byte(sb, *(alpha.data + v)); }
}

private void b64_encode(str_buf* sb, u8* p, i32 end, bool url) {
    str alpha = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    u8 c62 = cast(u8, url ? '-' : '+');
    u8 c63 = cast(u8, url ? '_' : '/');
    i32 i = 0;
    while end - i >= 3 {
        i32 n = (cast(i32, *(p + i)) << 16) | (cast(i32, *(p + i + 1)) << 8) | cast(i32, *(p + i + 2));
        b64_emit(sb, alpha, c62, c63, (n >> 18) & 0x3F);
        b64_emit(sb, alpha, c62, c63, (n >> 12) & 0x3F);
        b64_emit(sb, alpha, c62, c63, (n >> 6) & 0x3F);
        b64_emit(sb, alpha, c62, c63, n & 0x3F);
        i += 3;
    }
    i32 rem = end - i;
    if rem == 1 {
        i32 n = cast(i32, *(p + i)) << 16;
        b64_emit(sb, alpha, c62, c63, (n >> 18) & 0x3F);
        b64_emit(sb, alpha, c62, c63, (n >> 12) & 0x3F);
        if !url { str_buf_add_byte(sb, '='); str_buf_add_byte(sb, '='); }
    } else if rem == 2 {
        i32 n = (cast(i32, *(p + i)) << 16) | (cast(i32, *(p + i + 1)) << 8);
        b64_emit(sb, alpha, c62, c63, (n >> 18) & 0x3F);
        b64_emit(sb, alpha, c62, c63, (n >> 12) & 0x3F);
        b64_emit(sb, alpha, c62, c63, (n >> 6) & 0x3F);
        if !url { str_buf_add_byte(sb, '='); }
    }
}

private i32 b64_val(u8 c) {
    if c >= 'A' && c <= 'Z' { return c - 'A'; }
    if c >= 'a' && c <= 'z' { return c - 'a' + 26; }
    if c >= '0' && c <= '9' { return c - '0' + 52; }
    if c == '+' || c == '-' { return 62; }
    if c == '/' || c == '_' { return 63; }
    return -1;
}

private void b64_decode(str_buf* out, str s) {
    i32 acc = 0;
    i32 nbits = 0;
    for i32 i = 0; i < s.len; i++ {
        i32 v = b64_val(*(s.data + i));
        if v < 0 { continue; }
        acc = (acc << 6) | v;
        nbits += 6;
        if nbits >= 8 {
            nbits -= 8;
            str_buf_add_byte(out, cast(u8, (acc >> nbits) & 0xFF));
        }
    }
}

private void hex_decode(str_buf* out, str s) {
    i32 i = 0;
    while i + 1 < s.len {
        i32 hi = hex_val(*(s.data + i));
        i32 lo = hex_val(*(s.data + i + 1));
        if hi < 0 || lo < 0 { break; }
        str_buf_add_byte(out, cast(u8, (hi << 4) | lo));
        i += 2;
    }
    // an odd trailing char that is a hex digit still contributes nothing,
    // matching Node (it stops at the first byte it can't complete).
}

// Decodes a WTF-8 string to code points, pushing (cp & mask) per unit.
private void str_low_bytes(str_buf* out, str s, i32 mask) {
    i32 i = 0;
    while i < s.len {
        u32 cp = 0;
        i32 adv = bi_utf8_decode(s, i, &cp);
        str_buf_add_byte(out, cast(u8, cast(i32, cp) & mask));
        i += adv;
    }
}

// Encodes a JS string into raw bytes under the given encoding.
private void str_to_bytes(str_buf* out, str s, i32 enc) {
    if enc == ENC_UTF8 {
        str_buf_add_bytes(out, s.data, s.len);
    } else if enc == ENC_HEX {
        hex_decode(out, s);
    } else if enc == ENC_BASE64 || enc == ENC_BASE64URL {
        b64_decode(out, s);
    } else if enc == ENC_LATIN1 {
        str_low_bytes(out, s, 0xFF);
    } else if enc == ENC_ASCII {
        str_low_bytes(out, s, 0x7F);
    } else if enc == ENC_UTF16LE {
        // two bytes per UTF-16 code unit, low byte first; a code point above
        // the BMP occupies the surrogate pair it is stored as
        i32 i = 0;
        while i < s.len {
            u32 cp = 0;
            i32 adv = bi_utf8_decode(s, i, &cp);
            if adv <= 0 { break; }
            if cp > 0xFFFF {
                u32 x = cp - 0x10000;
                u32 hi = 0xD800 + (x >> 10);
                u32 lo = 0xDC00 + (x & 0x3FF);
                str_buf_add_byte(out, cast(u8, hi & 0xFF));
                str_buf_add_byte(out, cast(u8, (hi >> 8) & 0xFF));
                str_buf_add_byte(out, cast(u8, lo & 0xFF));
                str_buf_add_byte(out, cast(u8, (lo >> 8) & 0xFF));
            } else {
                str_buf_add_byte(out, cast(u8, cp & 0xFF));
                str_buf_add_byte(out, cast(u8, (cp >> 8) & 0xFF));
            }
            i += adv;
        }
    }
}

// Decodes `n` raw bytes into a JS string under the encoding.
private Value bytes_to_str_raw(VM* vm, u8* p, i32 n, i32 enc) {
    if enc == ENC_UTF8 && utf8_is_valid(p, n) {
        // the common case: well-formed text is the string's own bytes
        str s;
        s.data = p;
        s.len = n;
        return new_str(vm, s);
    }
    if enc == ENC_LATIN1 || enc == ENC_ASCII {
        // one byte in, one or two out
        u8* out = alloc<u8>(n > 0 ? n * 2 : 1);
        i32 w = 0;
        for i32 i = 0; i < n; i++ {
            i32 by = cast(i32, *(p + i));
            if enc == ENC_ASCII { by = by & 0x7F; }
            if by < 0x80 { *(out + w) = cast(u8, by); w++; }
            else {
                *(out + w) = cast(u8, 0xC0 | (by >> 6));
                *(out + w + 1) = cast(u8, 0x80 | (by & 0x3F));
                w += 2;
            }
        }
        str s;
        s.data = out;
        s.len = w;
        Value v = new_str(vm, s);
        free(out);
        return v;
    }
    if enc == ENC_HEX {
        str alpha = "0123456789abcdef";
        u8* out = alloc<u8>(n > 0 ? n * 2 : 1);
        for i32 i = 0; i < n; i++ {
            i32 by = cast(i32, *(p + i));
            *(out + i * 2) = *(alpha.data + (by >> 4));
            *(out + i * 2 + 1) = *(alpha.data + (by & 0xF));
        }
        str s;
        s.data = out;
        s.len = n * 2;
        Value v = new_str(vm, s);
        free(out);
        return v;
    }
    str_buf sb;
    str_buf_init(&sb);
    if enc == ENC_UTF8 {
        i32 i = 0;
        while i < n {
            i32 c = cast(i32, *(p + i));
            i32 need = 0;
            i32 cp = 0;
            // Range for the second byte. It is what rules out the overlong
            // forms and the surrogates, so no check is needed after decoding.
            i32 lo = 0x80;
            i32 hi = 0xBF;
            if c < 0x80 { need = 0; cp = c; }
            else if c >= 0xC2 && c <= 0xDF { need = 1; cp = c & 0x1F; }
            else if c >= 0xE0 && c <= 0xEF {
                need = 2;
                cp = c & 0x0F;
                if c == 0xE0 { lo = 0xA0; }
                if c == 0xED { hi = 0x9F; }
            } else if c >= 0xF0 && c <= 0xF4 {
                need = 3;
                cp = c & 0x07;
                if c == 0xF0 { lo = 0x90; }
                if c == 0xF4 { hi = 0x8F; }
            } else { need = -1; }
            i32 taken = 0;
            bool ok = need >= 0;
            if ok {
                for i32 k = 1; k <= need; k++ {
                    if i + k >= n { ok = false; break; }
                    i32 cc = cast(i32, *(p + i + k));
                    if cc < (k == 1 ? lo : 0x80) || cc > (k == 1 ? hi : 0xBF) { ok = false; break; }
                    cp = (cp << 6) | (cc & 0x3F);
                    taken++;
                }
            }
            u8[4] tmp;
            if ok {
                i32 m = bi_utf8_encode(&tmp[0], cast(u32, cp));
                str_buf_add_bytes(&sb, &tmp[0], m);
                i += need + 1;
            } else {
                // One replacement per maximal subpart, so a truncated tail is
                // a single error rather than one per leftover byte.
                i32 m = bi_utf8_encode(&tmp[0], cast(u32, 0xFFFD));
                str_buf_add_bytes(&sb, &tmp[0], m);
                i += 1 + taken;
            }
        }
    } else if enc == ENC_UTF16LE {
        i32 i = 0;
        while i + 1 < n {
            u32 unit = cast(u32, *(p + i)) | (cast(u32, *(p + i + 1)) << 8);
            i += 2;
            u32 cp = unit;
            // a leading surrogate joins the trailing one that follows it
            if unit >= 0xD800 && unit <= 0xDBFF && i + 1 < n {
                u32 lo = cast(u32, *(p + i)) | (cast(u32, *(p + i + 1)) << 8);
                if lo >= 0xDC00 && lo <= 0xDFFF {
                    cp = 0x10000 + ((unit - 0xD800) << 10) + (lo - 0xDC00);
                    i += 2;
                }
            }
            u8[4] tmp;
            i32 m = bi_utf8_encode(&tmp[0], cp);
            str_buf_add_bytes(&sb, &tmp[0], m);
        }
    } else {
        b64_encode(&sb, p, n, enc == ENC_BASE64URL);
    }
    str r = str_buf_to_str(&sb);
    Value v = new_str(vm, r);
    str_buf_free(&sb);
    return v;
}

// Decodes buffer bytes [start,end) into a JS string under the encoding. A
// plain array of numbers is gathered into bytes first.
private Value bytes_to_str(VM* vm, JsObject* b, i32 enc, i32 start, i32 end) {
    i32 total;
    u8* p = buf_ptr(b, &total);
    if start < 0 { start = 0; }
    if end > total { end = total; }
    i32 n = end - start;
    if n < 0 { n = 0; }
    if p != null {
        // the string is made from the buffer's own storage, which the
        // caller need not have rooted, so it is held here for the duration
        i32 rm = gc_root_mark(&vm.heap);
        gc_root(&vm.heap, value_cell(&b.head));
        Value v = bytes_to_str_raw(vm, p + start, n, enc);
        gc_root_reset(&vm.heap, rm);
        return v;
    }
    u8* tmp = alloc<u8>(n > 0 ? n : 1);
    for i32 i = 0; i < n; i++ { *(tmp + i) = cast(u8, buf_byte(b, start + i)); }
    Value v = bytes_to_str_raw(vm, tmp, n, enc);
    free(tmp);
    return v;
}

// --- Buffer statics ---

private Value nat_buffer_from(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value src = arg_at(args, argc, 0);
    if value_is_string(src) {
        i32 enc = buf_enc_arg(vm, arg_at(args, argc, 1), ENC_UTF8);
        if enc < 0 { return value_undefined(); }
        str_buf sb;
        str_buf_init(&sb);
        str_to_bytes(&sb, sview(src), enc);
        Value r = buf_from_bytes(vm, sb.data, sb.len);
        str_buf_free(&sb);
        return r;
    }
    if value_is_array(src) {
        JsObject* a = value_as_object(src);
        i32 n = a.elen;
        JsObject* b = buf_new(vm, n);
        for i32 i = 0; i < n; i++ {
            Value e = js_array_get(a, i);
            i32 by = value_is_number(e) ? (cast(i32, cast(i64, js_to_number(e))) & 0xFF) : 0;
            buf_set_byte(b, i, by);
        }
        return value_cell(&b.head);
    }
    // a typed array contributes its elements, copied rather than shared: only
    // the ArrayBuffer overload aliases its source
    if vm_is_typed_array(src) {
        JsObject* ta = value_as_object(src);
        i32 n = ta_len(vm, ta);
        JsObject* b = buf_new(vm, n);
        if ta_elem_size(ta_kind(vm, ta)) == 1 {
            i32 sn;
            i32 dn;
            u8* sp = ta_bytes(ta, &sn);
            u8* dp = ta_bytes(b, &dn);
            if sp != null && dp != null && n > 0 { memcpy(dp, sp, cast(i64, n)); }
            return value_cell(&b.head);
        }
        for i32 i = 0; i < n; i++ {
            Value e = vm_ta_get(vm, ta, i);
            i32 by = value_is_number(e) ? (cast(i32, cast(i64, js_to_number(e))) & 0xFF) : 0;
            buf_set_byte(b, i, by);
        }
        return value_cell(&b.head);
    }
    // Buffer.from(arrayBuffer[, byteOffset[, length]]): a view over the
    // caller's bytes, so writes through either side are seen by the other
    if is_arraybuffer(vm, src) {
        JsObject* ab = value_as_object(src);
        i32 total = ab_len(vm, ab);
        Value ov = arg_at(args, argc, 1);
        Value lv = arg_at(args, argc, 2);
        i32 off = value_is_undefined(ov) ? 0 : to_int_arg(ov);
        if off < 0 || off > total {
            vm_throw_error(vm, ERR_RANGE, "\"offset\" is outside of buffer bounds");
            return value_undefined();
        }
        i32 n = value_is_undefined(lv) ? total - off : to_int_arg(lv);
        if n < 0 || off + n > total {
            vm_throw_error(vm, ERR_RANGE, "\"length\" is outside of buffer bounds");
            return value_undefined();
        }
        return ta_make_as(vm, TA_KIND_U8, ab, off, n, vm.buffer_proto);
    }
    vm_throw_error(vm, ERR_TYPE, "The first argument must be of type string or an instance of Buffer, ArrayBuffer, or Array or an Array-like Object.");
    return value_undefined();
}

private Value nat_buffer_alloc(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 size = to_int_arg(arg_at(args, argc, 0));
    if size < 0 { size = 0; }
    JsObject* b = buf_new(vm, size);
    Value fill = arg_at(args, argc, 1);
    if value_is_number(fill) {
        i32 by = cast(i32, cast(i64, js_to_number(fill))) & 0xFF;
        i32 bn;
        u8* bp = ta_bytes(b, &bn);
        for i32 i = 0; i < bn; i++ { *(bp + i) = cast(u8, by); }
    } else if value_is_string(fill) {
        i32 enc = buf_parse_enc(arg_at(args, argc, 2), ENC_UTF8);
        str_buf sb;
        str_buf_init(&sb);
        str_to_bytes(&sb, sview(fill), enc);
        if sb.len > 0 {
            for i32 i = 0; i < size; i++ {
                buf_set_byte(b, i, cast(i32, *(sb.data + (i % sb.len))));
            }
        }
        str_buf_free(&sb);
    }
    return value_cell(&b.head);
}

private Value nat_buffer_concat(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value list = arg_at(args, argc, 0);
    if !value_is_array(list) { return value_cell(&buf_new(vm, 0).head); }
    JsObject* la = value_as_object(list);
    i32 total = 0;
    for i32 i = 0; i < la.elen; i++ {
        Value bv = js_array_get(la, i);
        if is_bytes_like(bv) { total += buf_len(value_as_object(bv)); }
    }
    Value tl = arg_at(args, argc, 1);
    i32 cap = value_is_number(tl) ? to_int_arg(tl) : total;
    if cap < 0 { cap = 0; }
    JsObject* out = buf_new(vm, cap);
    i32 pos = 0;
    for i32 i = 0; i < la.elen && pos < cap; i++ {
        Value bv = js_array_get(la, i);
        if is_bytes_like(bv) {
            JsObject* src = value_as_object(bv);
            i32 n;
            u8* sp = buf_ptr(src, &n);
            i32 take = n < cap - pos ? n : cap - pos;
            if sp != null {
                i32 on;
                u8* op = ta_bytes(out, &on);
                if take > 0 { memcpy(op + pos, sp, cast(i64, take)); }
                pos += take;
            } else {
                for i32 j = 0; j < take; j++ {
                    buf_set_byte(out, pos, buf_byte(src, j));
                    pos++;
                }
            }
        }
    }
    return value_cell(&out.head);
}

private Value nat_buffer_is_buffer(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return value_bool(is_buffer(as_vm(vmp), arg_at(args, argc, 0)));
}

private Value nat_buffer_byte_length(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value v = arg_at(args, argc, 0);
    if vm_is_typed_array(v) { return value_number(cast(f64, buf_len(value_as_object(v)))); }
    if is_arraybuffer(vm, v) { return value_number(cast(f64, ab_len(vm, value_as_object(v)))); }
    if !value_is_string(v) { return value_number(0.0); }
    i32 enc = buf_parse_enc(arg_at(args, argc, 1), ENC_UTF8);
    str_buf sb;
    str_buf_init(&sb);
    str_to_bytes(&sb, sview(v), enc);
    i32 n = sb.len;
    str_buf_free(&sb);
    return value_number(cast(f64, n));
}

// --- Buffer methods ---

private Value nat_buf_to_string(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    if !value_is_object(thisv) { return new_str(vm, ""); }
    JsObject* b = value_as_object(thisv);
    i32 enc = buf_enc_arg(vm, arg_at(args, argc, 0), ENC_UTF8);
    if enc < 0 { return value_undefined(); }
    i32 len = buf_len(b);
    Value sv = arg_at(args, argc, 1);
    Value ev = arg_at(args, argc, 2);
    i32 start = value_is_undefined(sv) ? 0 : buf_clamp(to_int_arg(sv), len);
    i32 end = value_is_undefined(ev) ? len : buf_clamp(to_int_arg(ev), len);
    if start > end { start = end; }
    return bytes_to_str(vm, b, enc, start, end);
}

private Value nat_buf_slice(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    if !vm_is_typed_array(thisv) { return value_cell(&buf_new(vm, 0).head); }
    JsObject* b = value_as_object(thisv);
    i32 len = buf_len(b);
    Value sv = arg_at(args, argc, 0);
    Value ev = arg_at(args, argc, 1);
    i32 start = value_is_undefined(sv) ? 0 : buf_clamp(to_int_arg(sv), len);
    i32 end = value_is_undefined(ev) ? len : buf_clamp(to_int_arg(ev), len);
    i32 n = end - start;
    if n < 0 { n = 0; }
    // a view, not a copy: writing through the slice writes the original
    return buf_view(vm, b, start, n);
}

private Value nat_buf_equals(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    Value ov = arg_at(args, argc, 0);
    if !is_bytes_like(thisv) || !is_bytes_like(ov) { return value_bool(false); }
    JsObject* a = value_as_object(thisv);
    JsObject* b = value_as_object(ov);
    i32 n;
    i32 m;
    u8* ap = buf_ptr(a, &n);
    u8* bp = buf_ptr(b, &m);
    if n != m { return value_bool(false); }
    if ap != null && bp != null {
        for i32 i = 0; i < n; i++ { if *(ap + i) != *(bp + i) { return value_bool(false); } }
        return value_bool(true);
    }
    for i32 i = 0; i < n; i++ {
        if buf_byte(a, i) != buf_byte(b, i) { return value_bool(false); }
    }
    return value_bool(true);
}

private Value nat_buf_compare(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    Value ov = arg_at(args, argc, 0);
    if !is_bytes_like(thisv) || !is_bytes_like(ov) { return value_number(0.0); }
    JsObject* a = value_as_object(thisv);
    JsObject* b = value_as_object(ov);
    i32 alen;
    i32 blen;
    u8* ap = buf_ptr(a, &alen);
    u8* bp = buf_ptr(b, &blen);
    i32 n = alen < blen ? alen : blen;
    for i32 i = 0; i < n; i++ {
        i32 x = ap != null ? cast(i32, *(ap + i)) : buf_byte(a, i);
        i32 y = bp != null ? cast(i32, *(bp + i)) : buf_byte(b, i);
        if x < y { return value_number(-1.0); }
        if x > y { return value_number(1.0); }
    }
    if alen < blen { return value_number(-1.0); }
    if alen > blen { return value_number(1.0); }
    return value_number(0.0);
}

private Value nat_buf_copy(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    Value tv = arg_at(args, argc, 0);
    if !is_bytes_like(thisv) || !is_bytes_like(tv) { return value_number(0.0); }
    JsObject* src = value_as_object(thisv);
    JsObject* tgt = value_as_object(tv);
    i32 slen = buf_len(src);
    i32 tlen = buf_len(tgt);
    i32 tstart = value_is_undefined(arg_at(args, argc, 1)) ? 0 : to_int_arg(arg_at(args, argc, 1));
    i32 sstart = value_is_undefined(arg_at(args, argc, 2)) ? 0 : to_int_arg(arg_at(args, argc, 2));
    i32 send = value_is_undefined(arg_at(args, argc, 3)) ? slen : to_int_arg(arg_at(args, argc, 3));
    if sstart < 0 { sstart = 0; }
    if send > slen { send = slen; }
    if tstart < 0 { tstart = 0; }
    i32 count = send - sstart;
    if count > tlen - tstart { count = tlen - tstart; }
    if count <= 0 { return value_number(0.0); }
    // through a copy: source and target may be the same storage
    u8* tmp = alloc<u8>(count);
    i32 sn;
    i32 tn;
    u8* sp = buf_ptr(src, &sn);
    u8* tp = buf_ptr(tgt, &tn);
    if sp != null { memcpy(tmp, sp + sstart, cast(i64, count)); }
    else { for i32 i = 0; i < count; i++ { *(tmp + i) = cast(u8, buf_byte(src, sstart + i)); } }
    if tp != null { memcpy(tp + tstart, tmp, cast(i64, count)); }
    else { for i32 i = 0; i < count; i++ { buf_set_byte(tgt, tstart + i, cast(i32, *(tmp + i))); } }
    free(tmp);
    return value_number(cast(f64, count));
}

private Value nat_buf_fill(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    JsObject* b = value_as_object(thisv);
    i32 len = buf_len(b);
    Value fv = arg_at(args, argc, 0);
    Value sv = arg_at(args, argc, 1);
    Value ev = arg_at(args, argc, 2);
    i32 start = value_is_undefined(sv) ? 0 : buf_clamp(to_int_arg(sv), len);
    i32 end = value_is_undefined(ev) ? len : buf_clamp(to_int_arg(ev), len);
    if value_is_number(fv) {
        i32 by = cast(i32, cast(i64, js_to_number(fv))) & 0xFF;
        i32 bn;
        u8* bp = buf_ptr(b, &bn);
        if bp != null { for i32 i = start; i < end; i++ { *(bp + i) = cast(u8, by); } }
        else { for i32 i = start; i < end; i++ { buf_set_byte(b, i, by); } }
    } else if value_is_string(fv) {
        i32 enc = buf_parse_enc(arg_at(args, argc, 3), ENC_UTF8);
        str_buf pb;
        str_buf_init(&pb);
        str_to_bytes(&pb, sview(fv), enc);
        if pb.len > 0 {
            for i32 i = start; i < end; i++ {
                buf_set_byte(b, i, cast(i32, *(pb.data + ((i - start) % pb.len))));
            }
        }
        str_buf_free(&pb);
    }
    return thisv;
}

private Value nat_buf_write(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    JsObject* b = value_as_object(thisv);
    Value sv = arg_at(args, argc, 0);
    if !value_is_string(sv) { return value_number(0.0); }
    // write(str, [offset], [length], [encoding]) -- any of the three trailing
    // arguments may be left out, so a string in the offset slot is the encoding
    Value a1 = arg_at(args, argc, 1);
    Value a2 = arg_at(args, argc, 2);
    Value a3 = arg_at(args, argc, 3);
    VM* vm = as_vm(vmp);
    i32 enc = ENC_UTF8;
    i32 offset = 0;
    i32 lenarg = -1;
    if value_is_string(a1) {
        enc = buf_enc_arg(vm, a1, ENC_UTF8);
    } else {
        offset = value_is_undefined(a1) ? 0 : to_int_arg(a1);
        if value_is_string(a2) { enc = buf_enc_arg(vm, a2, ENC_UTF8); }
        else {
            if !value_is_undefined(a2) { lenarg = to_int_arg(a2); }
            enc = buf_enc_arg(vm, a3, ENC_UTF8);
        }
    }
    if enc < 0 { return value_undefined(); }
    if offset < 0 { offset = 0; }
    i32 avail = buf_len(b) - offset;
    if avail < 0 { avail = 0; }
    i32 maxlen = lenarg >= 0 ? lenarg : avail;
    if maxlen > avail { maxlen = avail; }
    str_buf sb;
    str_buf_init(&sb);
    str_to_bytes(&sb, sview(sv), enc);
    i32 n = sb.len < maxlen ? sb.len : maxlen;
    for i32 i = 0; i < n; i++ { buf_set_byte(b, offset + i, cast(i32, *(sb.data + i))); }
    str_buf_free(&sb);
    return value_number(cast(f64, n));
}

// Byte position of a number or substring needle, or -1.
private i32 buf_find_dir(VM* vm, JsObject* b, Value needle, i32 begin, i32 enc, bool last) {
    i32 len = buf_len(b);
    if begin < 0 { begin = len + begin; }
    if begin < 0 { begin = 0; }
    if value_is_number(needle) {
        i32 by = cast(i32, cast(i64, js_to_number(needle))) & 0xFF;
        if last {
            i32 from_i = begin > len - 1 ? len - 1 : begin;
            for i32 i = from_i; i >= 0; i-- {
                if buf_byte(b, i) == by { return i; }
            }
            return -1;
        }
        for i32 i = begin; i < len; i++ {
            if buf_byte(b, i) == by { return i; }
        }
        return -1;
    }
    str_buf sb;
    str_buf_init(&sb);
    if value_is_string(needle) {
        str_to_bytes(&sb, sview(needle), enc);
    } else if is_bytes_like(needle) {
        // a Buffer (or any byte array) is matched by its contents
        JsObject* nb = value_as_object(needle);
        i32 nn = buf_len(nb);
        for i32 i = 0; i < nn; i++ { str_buf_add_byte(&sb, cast(u8, buf_byte(nb, i))); }
    } else {
        str_buf_free(&sb);
        return -1;
    }
    i32 nl = sb.len;
    i32 found = -1;
    if nl == 0 {
        found = begin <= len ? begin : len;
    } else if last {
        i32 start_i = begin > len - nl ? len - nl : begin;
        for i32 i = start_i; i >= 0; i-- {
            bool ok = true;
            for i32 j = 0; j < nl; j++ {
                if buf_byte(b, i + j) != cast(i32, *(sb.data + j)) { ok = false; break; }
            }
            if ok { found = i; break; }
        }
    } else {
        for i32 i = begin; i + nl <= len; i++ {
            bool ok = true;
            for i32 j = 0; j < nl; j++ {
                if buf_byte(b, i + j) != cast(i32, *(sb.data + j)) { ok = false; break; }
            }
            if ok { found = i; break; }
        }
    }
    str_buf_free(&sb);
    return found;
}

private Value nat_buf_index_of(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* b = value_as_object(thisv);
    i32 begin = value_is_undefined(arg_at(args, argc, 1)) ? 0 : to_int_arg(arg_at(args, argc, 1));
    i32 enc = buf_parse_enc(arg_at(args, argc, 2), ENC_UTF8);
    return value_number(cast(f64, buf_find_dir(vm, b, arg_at(args, argc, 0), begin, enc, false)));
}

// Searching backwards; the offset defaults to the last position rather than
// the first, so an absent argument scans the whole buffer.
private Value nat_buf_last_index_of(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* b = value_as_object(thisv);
    i32 begin = value_is_undefined(arg_at(args, argc, 1))
        ? buf_len(b) : to_int_arg(arg_at(args, argc, 1));
    i32 enc = buf_parse_enc(arg_at(args, argc, 2), ENC_UTF8);
    return value_number(cast(f64, buf_find_dir(vm, b, arg_at(args, argc, 0), begin, enc, true)));
}

private Value nat_buf_includes(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* b = value_as_object(thisv);
    i32 begin = value_is_undefined(arg_at(args, argc, 1)) ? 0 : to_int_arg(arg_at(args, argc, 1));
    i32 enc = buf_parse_enc(arg_at(args, argc, 2), ENC_UTF8);
    return value_bool(buf_find_dir(vm, b, arg_at(args, argc, 0), begin, enc, false) >= 0);
}

private Value nat_buf_to_json(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* b = value_as_object(thisv);
    JsObject* obj = js_new_object(&vm.heap, vm.object_proto);
    vm_push(vm, value_cell(&obj.head));
    def_value_enum(vm, obj, "type", new_str(vm, "Buffer"));
    JsObject* data = js_new_array(&vm.heap, vm.array_proto);
    def_value_enum(vm, obj, "data", value_cell(&data.head));
    i32 n = buf_len(b);
    for i32 i = 0; i < n; i++ {
        js_array_set(data, i, value_number(cast(f64, buf_byte(b, i))));
    }
    vm_pop(vm);
    return value_cell(&obj.head);
}

private Value nat_buffer_ctor(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value a = arg_at(args, argc, 0);
    // Legacy new Buffer(...) forms: number -> alloc, string/array -> from.
    if value_is_number(a) {
        i32 size = cast(i32, cast(i64, js_to_number(a)));
        if size < 0 { size = 0; }
        return value_cell(&buf_new(vm, size).head);
    }
    return nat_buffer_from(vmp, callee, thisv, args, argc);
}

// --- TypedArray natives ----------------------------------------------------

private JsObject* this_ta(VM* vm, Value thisv) {
    if !vm_is_typed_array(thisv) {
        vm_throw_error(vm, ERR_TYPE, "method called on a non-typed-array");
        return null;
    }
    return value_as_object(thisv);
}

// Prototype getters (so length/byteLength/byteOffset/buffer are not own
// properties, matching Node's hasOwnProperty / Object.keys behaviour).
private Value nat_ta_get_length(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* o = this_ta(vm, thisv);
    if o == null { return value_undefined(); }
    return value_int(ta_len(vm, o));
}

private Value nat_ta_get_bytelength(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* o = this_ta(vm, thisv);
    if o == null { return value_undefined(); }
    return value_int(ta_len(vm, o) * ta_elem_size(ta_kind(vm, o)));
}

private Value nat_ta_get_byteoffset(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* o = this_ta(vm, thisv);
    if o == null { return value_undefined(); }
    return value_int(ta_off(vm, o));
}

private Value nat_ta_get_buffer(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* o = this_ta(vm, thisv);
    if o == null { return value_undefined(); }
    JsObject* buf = ta_buffer(vm, o);
    return buf == null ? value_undefined() : value_cell(&buf.head);
}

private Value nat_ab_get_bytelength(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    if !is_arraybuffer(vm, thisv) {
        vm_throw_error(vm, ERR_TYPE, "Method get ArrayBuffer.prototype.byteLength called on incompatible receiver");
        return value_undefined();
    }
    return value_int(ab_len(vm, value_as_object(thisv)));
}

private Value nat_arraybuffer_ctor(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 len = to_int_arg(arg_at(args, argc, 0));
    if len < 0 {
        vm_throw_error(vm, ERR_RANGE, "Invalid array buffer length");
        return value_undefined();
    }
    return value_cell(&ab_new(vm, len).head);
}

private Value nat_ab_slice(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    if !is_arraybuffer(vm, thisv) { return value_undefined(); }
    JsObject* ab = value_as_object(thisv);
    i32 len = ab_len(vm, ab);
    i32 b = buf_clamp(argc > 0 ? to_int_arg(arg_at(args, argc, 0)) : 0, len);
    i32 e = len;
    if argc > 1 && !value_is_undefined(arg_at(args, argc, 1)) {
        e = buf_clamp(to_int_arg(arg_at(args, argc, 1)), len);
    }
    if e < b { e = b; }
    i32 n = e - b;
    JsObject* nb = ab_new(vm, n);
    GcBytes* src = value_as_bytes(*(ab.elems));
    GcBytes* dst = value_as_bytes(*(nb.elems));
    if n > 0 { memcpy(gb_data(dst), gb_data(src) + b, cast(i64, n)); }
    return value_cell(&nb.head);
}

private Value nat_ab_isview(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value v = arg_at(args, argc, 0);
    if vm_is_typed_array(v) || is_dataview(vm, v) { return value_bool(true); }
    return value_bool(false);
}

// The one typed-array constructor; the element kind comes from env0, set
// per global (Int8Array..Float64Array) at install time.
private Value nat_ta_ctor(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 kind = value_as_int(value_as_native(callee).env0);
    i32 esz = ta_elem_size(kind);
    Value a0 = arg_at(args, argc, 0);

    if is_arraybuffer(vm, a0) {
        JsObject* ab = value_as_object(a0);
        i32 ablen = ab_len(vm, ab);
        i32 boff = argc > 1 ? to_int_arg(arg_at(args, argc, 1)) : 0;
        // the offset has to land on an element boundary and inside the buffer
        if boff < 0 || boff > ablen || (boff % esz) != 0 {
            vm_throw_error(vm, ERR_RANGE, "start offset is outside the buffer or misaligned");
            return value_undefined();
        }
        i32 len;
        if argc > 2 && !value_is_undefined(arg_at(args, argc, 2)) {
            len = to_int_arg(arg_at(args, argc, 2));
            if len < 0 || boff + len * esz > ablen {
                vm_throw_error(vm, ERR_RANGE, "length is outside the buffer");
                return value_undefined();
            }
        } else {
            // without an explicit length the remainder must divide evenly
            if ((ablen - boff) % esz) != 0 {
                vm_throw_error(vm, ERR_RANGE, "buffer length is not a multiple of the element size");
                return value_undefined();
            }
            len = (ablen - boff) / esz;
        }
        return ta_make(vm, kind, ab, boff, len);
    }
    // Copy from an array, typed array, array-like, or any iterable. Maps, sets
    // and generators are their own cell kinds, so they are named explicitly.
    if value_is_object(a0) || value_is_map(a0) || value_is_generator(a0) {
        Value[1] fa = { a0 };
        Value arr = nat_array_from(vmp, callee, value_undefined(), &fa[0], 1);
        if vm.has_pending { return value_undefined(); }
        vm_push(vm, arr);
        JsObject* sa = value_as_object(arr);
        i32 n = sa.elen;
        Value rv = ta_alloc(vm, kind, n);
        vm_push(vm, rv);
        JsObject* out = value_as_object(rv);
        for i32 i = 0; i < n; i++ {
            vm_ta_set(vm, out, i, js_array_get(sa, i));
        }
        vm.sp -= 2;
        return rv;
    }
    i32 len = value_is_number(a0) ? to_int_arg(a0) : 0;
    if len < 0 {
        vm_throw_error(vm, ERR_RANGE, "Invalid typed array length");
        return value_undefined();
    }
    return ta_alloc(vm, kind, len);
}

private Value nat_ta_from(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 kind = value_as_int(value_as_native(callee).env0);
    Value src = arg_at(args, argc, 0);
    Value mapfn = arg_at(args, argc, 1);
    Value[2] fa = { src, mapfn };
    Value arr = nat_array_from(vmp, callee, value_undefined(), &fa[0], value_is_callable(mapfn) ? 2 : 1);
    if vm.has_pending { return value_undefined(); }
    vm_push(vm, arr);
    JsObject* sa = value_as_object(arr);
    i32 n = sa.elen;
    Value rv = ta_alloc(vm, kind, n);
    vm_push(vm, rv);
    JsObject* out = value_as_object(rv);
    for i32 i = 0; i < n; i++ {
        vm_ta_set(vm, out, i, js_array_get(sa, i));
    }
    vm.sp -= 2;
    return rv;
}

private Value nat_ta_of(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 kind = value_as_int(value_as_native(callee).env0);
    Value rv = ta_alloc(vm, kind, argc);
    vm_push(vm, rv);
    JsObject* out = value_as_object(rv);
    for i32 i = 0; i < argc; i++ {
        vm_ta_set(vm, out, i, *(args + i));
    }
    vm_pop(vm);
    return rv;
}

// Normalizes a relative index (negatives count from the end) into [0,len].
private i32 ta_rel(i32 i, i32 len) {
    if i < 0 {
        i = len + i;
        if i < 0 { i = 0; }
    } else if i > len {
        i = len;
    }
    return i;
}

private Value nat_ta_at(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* o = this_ta(vm, thisv);
    if o == null { return value_undefined(); }
    i32 len = ta_len(vm, o);
    i32 i = to_int_arg(arg_at(args, argc, 0));
    if i < 0 { i += len; }
    if i < 0 || i >= len { return value_undefined(); }
    return vm_ta_get(vm, o, i);
}

private Value nat_ta_fill(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* o = this_ta(vm, thisv);
    if o == null { return value_undefined(); }
    i32 len = ta_len(vm, o);
    Value v = arg_at(args, argc, 0);
    i32 start = argc > 1 ? ta_rel(to_int_sat(arg_at(args, argc, 1)), len) : 0;
    i32 end = len;
    if argc > 2 && !value_is_undefined(arg_at(args, argc, 2)) {
        end = ta_rel(to_int_sat(arg_at(args, argc, 2)), len);
    }
    for i32 i = start; i < end; i++ { vm_ta_set(vm, o, i, v); }
    return thisv;
}

private Value nat_ta_reverse(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* o = this_ta(vm, thisv);
    if o == null { return value_undefined(); }
    i32 len = ta_len(vm, o);
    for i32 i = 0; i < len / 2; i++ {
        Value a = vm_ta_get(vm, o, i);
        Value b = vm_ta_get(vm, o, len - 1 - i);
        vm_ta_set(vm, o, i, b);
        vm_ta_set(vm, o, len - 1 - i, a);
    }
    return thisv;
}

// Typed arrays sort numerically by default, unlike Array.prototype.sort which
// compares string forms. Insertion sort keeps it stable and in place.
private Value nat_ta_sort(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* o = this_ta(vm, thisv);
    if o == null { return value_undefined(); }
    Value cmp = arg_at(args, argc, 0);
    bool has_cmp = value_is_callable(cmp);
    i32 len = ta_len(vm, o);
    for i32 i = 1; i < len; i++ {
        Value cur = vm_ta_get(vm, o, i);
        i32 j = i - 1;
        while j >= 0 {
            Value prev = vm_ta_get(vm, o, j);
            bool after = false;
            if has_cmp {
                Value[2] ca = { prev, cur };
                Value r = vm_call_value(vm, cmp, value_undefined(), &ca[0], 2);
                if vm.has_pending { return value_undefined(); }
                after = js_to_number(r) > 0.0;
            } else {
                f64 a = js_to_number(prev);
                f64 b = js_to_number(cur);
                after = a > b;
            }
            if !after { break; }
            vm_ta_set(vm, o, j + 1, prev);
            j--;
        }
        vm_ta_set(vm, o, j + 1, cur);
    }
    return thisv;
}

private Value nat_ta_copywithin(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* o = this_ta(vm, thisv);
    if o == null { return value_undefined(); }
    i32 len = ta_len(vm, o);
    i32 tgt = rel_index(to_int_sat(arg_at(args, argc, 0)), len);
    i32 src = rel_index(to_int_sat(arg_at(args, argc, 1)), len);
    i32 end = len;
    if !value_is_undefined(arg_at(args, argc, 2)) {
        end = rel_index(to_int_sat(arg_at(args, argc, 2)), len);
    }
    i32 count = end - src;
    if count > len - tgt { count = len - tgt; }
    if count <= 0 { return thisv; }
    // copy through a buffer so overlapping ranges stay correct
    Value* tmp = alloc<Value>(count);
    for i32 i = 0; i < count; i++ { *(tmp + i) = vm_ta_get(vm, o, src + i); }
    for i32 i = 0; i < count; i++ { vm_ta_set(vm, o, tgt + i, *(tmp + i)); }
    free(tmp);
    return thisv;
}

private Value nat_ta_join(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* o = this_ta(vm, thisv);
    if o == null { return value_undefined(); }
    i32 len = ta_len(vm, o);
    str sep = ",";
    i32 rm = gc_root_mark(&vm.heap);
    Value sepv = arg_at(args, argc, 0);
    if !value_is_undefined(sepv) {
        Value ss = js_to_string_value(vm, sepv);
        gc_root(&vm.heap, ss);
        sep = sview(ss);
    }
    str_buf sb;
    str_buf_init(&sb);
    for i32 i = 0; i < len; i++ {
        if i > 0 { str_buf_add(&sb, sep); }
        Value es = js_to_string_value(vm, vm_ta_get(vm, o, i));
        gc_root(&vm.heap, es);
        str_buf_add(&sb, sview(es));
    }
    Value r = new_str(vm, str_buf_to_str(&sb));
    str_buf_free(&sb);
    gc_root_reset(&vm.heap, rm);
    return r;
}

private Value nat_ta_tostring(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return nat_ta_join(vmp, callee, thisv, null, 0);
}

private Value nat_ta_indexof(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* o = this_ta(vm, thisv);
    if o == null { return value_int(-1); }
    i32 len = ta_len(vm, o);
    f64 s = js_to_number(arg_at(args, argc, 0));
    i32 start = argc > 1 ? to_int_arg(arg_at(args, argc, 1)) : 0;
    if start < 0 { start = len + start; if start < 0 { start = 0; } }
    for i32 i = start; i < len; i++ {
        if js_to_number(vm_ta_get(vm, o, i)) == s { return value_int(i); }
    }
    return value_int(-1);
}

private Value nat_ta_lastindexof(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* o = this_ta(vm, thisv);
    if o == null { return value_int(-1); }
    i32 len = ta_len(vm, o);
    f64 s = js_to_number(arg_at(args, argc, 0));
    i32 start = len - 1;
    if argc > 1 {
        start = to_int_arg(arg_at(args, argc, 1));
        if start < 0 { start = len + start; }
        if start >= len { start = len - 1; }
    }
    for i32 i = start; i >= 0; i-- {
        if js_to_number(vm_ta_get(vm, o, i)) == s { return value_int(i); }
    }
    return value_int(-1);
}

private Value nat_ta_includes(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* o = this_ta(vm, thisv);
    if o == null { return value_bool(false); }
    i32 len = ta_len(vm, o);
    f64 s = js_to_number(arg_at(args, argc, 0));
    bool snan = s != s;
    i32 start = argc > 1 ? to_int_arg(arg_at(args, argc, 1)) : 0;
    if start < 0 { start = len + start; if start < 0 { start = 0; } }
    for i32 i = start; i < len; i++ {
        f64 e = js_to_number(vm_ta_get(vm, o, i));
        if e == s { return value_bool(true); }
        if snan && e != e { return value_bool(true); }
    }
    return value_bool(false);
}

private Value nat_ta_subarray(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* o = this_ta(vm, thisv);
    if o == null { return value_undefined(); }
    i32 len = ta_len(vm, o);
    i32 kind = ta_kind(vm, o);
    i32 boff = ta_off(vm, o);
    i32 esz = ta_elem_size(kind);
    JsObject* buf = ta_buffer(vm, o);
    i32 b = argc > 0 ? ta_rel(to_int_sat(arg_at(args, argc, 0)), len) : 0;
    i32 e = len;
    if argc > 1 && !value_is_undefined(arg_at(args, argc, 1)) {
        e = ta_rel(to_int_sat(arg_at(args, argc, 1)), len);
    }
    if e < b { e = b; }
    return ta_make(vm, kind, buf, boff + b * esz, e - b);
}

private Value nat_ta_slice(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* o = this_ta(vm, thisv);
    if o == null { return value_undefined(); }
    i32 len = ta_len(vm, o);
    i32 b = argc > 0 ? ta_rel(to_int_sat(arg_at(args, argc, 0)), len) : 0;
    i32 e = len;
    if argc > 1 && !value_is_undefined(arg_at(args, argc, 1)) {
        e = ta_rel(to_int_sat(arg_at(args, argc, 1)), len);
    }
    if e < b { e = b; }
    i32 n = e - b;
    i32 rm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, thisv);
    Value rv = ta_alloc_like(vm, o, n);
    gc_root(&vm.heap, rv);
    JsObject* out = value_as_object(rv);
    for i32 i = 0; i < n; i++ { vm_ta_set(vm, out, i, vm_ta_get(vm, o, b + i)); }
    gc_root_reset(&vm.heap, rm);
    return rv;
}

private Value nat_ta_set_meth(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* o = this_ta(vm, thisv);
    if o == null { return value_undefined(); }
    i32 len = ta_len(vm, o);
    i32 offset = argc > 1 ? to_int_arg(arg_at(args, argc, 1)) : 0;
    if offset < 0 {
        vm_throw_error(vm, ERR_RANGE, "offset is out of bounds");
        return value_undefined();
    }
    // A view of the same element kind copies as bytes, through a temporary
    // since the two may overlap.
    Value srcv = arg_at(args, argc, 0);
    if vm_is_typed_array(srcv) && ta_kind(vm, value_as_object(srcv)) == ta_kind(vm, o) {
        JsObject* so = value_as_object(srcv);
        i32 sn;
        i32 dn;
        u8* sp = ta_bytes(so, &sn);
        u8* dp = ta_bytes(o, &dn);
        i32 es = ta_elem_size(ta_kind(vm, o));
        i32 n = ta_len(vm, so);
        if offset + n > len {
            vm_throw_error(vm, ERR_RANGE, "offset is out of bounds");
            return value_undefined();
        }
        if sp != null && dp != null && sn > 0 {
            u8* tmp = alloc<u8>(sn);
            memcpy(tmp, sp, cast(i64, sn));
            memcpy(dp + offset * es, tmp, cast(i64, sn));
            free(tmp);
        }
        return value_undefined();
    }
    // Snapshot the source into a plain array so overlapping views are safe.
    Value[1] fa = { arg_at(args, argc, 0) };
    Value arr = nat_array_from(vmp, callee, value_undefined(), &fa[0], 1);
    if vm.has_pending { return value_undefined(); }
    vm_push(vm, arr);
    JsObject* sa = value_as_object(arr);
    i32 n = sa.elen;
    if offset + n > len {
        vm_pop(vm);
        vm_throw_error(vm, ERR_RANGE, "offset is out of bounds");
        return value_undefined();
    }
    for i32 i = 0; i < n; i++ { vm_ta_set(vm, o, offset + i, js_array_get(sa, i)); }
    vm_pop(vm);
    return value_undefined();
}

// Shared implementation for the callback iterators (map/filter/... modes).
private Value ta_iterate(VM* vm, Value thisv, Value* args, i32 argc, i32 mode) {
    JsObject* o = this_ta(vm, thisv);
    if o == null { return value_undefined(); }
    Value fun = arg_at(args, argc, 0);
    if !value_is_callable(fun) {
        vm_throw_error(vm, ERR_TYPE, "callback is not a function");
        return value_undefined();
    }
    i32 len = ta_len(vm, o);
    i32 rm = gc_root_mark(&vm.heap);
    JsObject* out = null;
    JsObject* tmp = null;
    if mode == IT_MAP {
        Value rv = ta_alloc_like(vm, o, len);
        gc_root(&vm.heap, rv);
        out = value_as_object(rv);
    } else if mode == IT_FILTER {
        tmp = js_new_array(&vm.heap, vm.array_proto);
        gc_root(&vm.heap, value_cell(&tmp.head));
    }
    i32 kept = 0;
    for i32 i = 0; i < len; i++ {
        Value e = vm_ta_get(vm, o, i);
        Value[3] cargs = { e, value_int(i), thisv };
        Value r = vm_call_value(vm, fun, value_undefined(), &cargs[0], 3);
        if vm.has_pending { gc_root_reset(&vm.heap, rm); return value_undefined(); }
        if mode == IT_MAP {
            vm_ta_set(vm, out, i, r);
        } else if mode == IT_FILTER {
            if js_truthy(r) { js_array_set(tmp, kept, e); kept++; }
        } else if mode == IT_SOME {
            if js_truthy(r) { gc_root_reset(&vm.heap, rm); return value_bool(true); }
        } else if mode == IT_EVERY {
            if !js_truthy(r) { gc_root_reset(&vm.heap, rm); return value_bool(false); }
        } else if mode == IT_FIND {
            if js_truthy(r) { gc_root_reset(&vm.heap, rm); return e; }
        } else if mode == IT_FINDINDEX {
            if js_truthy(r) { gc_root_reset(&vm.heap, rm); return value_int(i); }
        }
    }
    if mode == IT_MAP {
        Value rv = value_cell(&out.head);
        gc_root_reset(&vm.heap, rm);
        return rv;
    }
    if mode == IT_FILTER {
        Value rv = ta_alloc_like(vm, o, kept);
        vm_push(vm, rv);
        JsObject* res = value_as_object(rv);
        for i32 i = 0; i < kept; i++ { vm_ta_set(vm, res, i, js_array_get(tmp, i)); }
        vm.sp--;
        gc_root_reset(&vm.heap, rm);
        return rv;
    }
    gc_root_reset(&vm.heap, rm);
    if mode == IT_SOME { return value_bool(false); }
    if mode == IT_EVERY { return value_bool(true); }
    if mode == IT_FINDINDEX { return value_int(-1); }
    return value_undefined();
}

private Value nat_ta_map(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return ta_iterate(as_vm(vmp), thisv, args, argc, IT_MAP);
}
private Value nat_ta_filter(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return ta_iterate(as_vm(vmp), thisv, args, argc, IT_FILTER);
}
private Value nat_ta_foreach(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return ta_iterate(as_vm(vmp), thisv, args, argc, IT_FOREACH);
}
private Value nat_ta_some(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return ta_iterate(as_vm(vmp), thisv, args, argc, IT_SOME);
}
private Value nat_ta_every(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return ta_iterate(as_vm(vmp), thisv, args, argc, IT_EVERY);
}
private Value nat_ta_find(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return ta_iterate(as_vm(vmp), thisv, args, argc, IT_FIND);
}
private Value nat_ta_findindex(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return ta_iterate(as_vm(vmp), thisv, args, argc, IT_FINDINDEX);
}

// The reverse-scanning pair, walked directly since ta_iterate goes forwards.
private Value ta_find_last(VM* vm, Value thisv, Value* args, i32 argc, bool want_index) {
    JsObject* o = this_ta(vm, thisv);
    if o == null { return value_undefined(); }
    Value fun = arg_at(args, argc, 0);
    if !value_is_callable(fun) {
        vm_throw_error(vm, ERR_TYPE, "callback is not a function");
        return value_undefined();
    }
    i32 n = ta_len(vm, o);
    for i32 i = n - 1; i >= 0; i-- {
        Value e = vm_ta_get(vm, o, i);
        Value[3] ca = { e, value_int(i), thisv };
        Value r = vm_call_value(vm, fun, arg_at(args, argc, 1), &ca[0], 3);
        if vm.has_pending { return value_undefined(); }
        if js_truthy(r) { return want_index ? value_int(i) : e; }
    }
    return want_index ? value_int(0 - 1) : value_undefined();
}

private Value nat_ta_findlast(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return ta_find_last(as_vm(vmp), thisv, args, argc, false);
}

private Value nat_ta_findlastindex(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return ta_find_last(as_vm(vmp), thisv, args, argc, true);
}

private Value ta_reduce_impl(VM* vm, Value thisv, Value* args, i32 argc, bool right) {
    JsObject* o = this_ta(vm, thisv);
    if o == null { return value_undefined(); }
    Value fun = arg_at(args, argc, 0);
    if !value_is_callable(fun) {
        vm_throw_error(vm, ERR_TYPE, "callback is not a function");
        return value_undefined();
    }
    i32 len = ta_len(vm, o);
    i32 i = right ? len - 1 : 0;
    i32 step = right ? -1 : 1;
    Value acc;
    if argc > 1 {
        acc = *(args + 1);
    } else {
        if len == 0 {
            vm_throw_error(vm, ERR_TYPE, "Reduce of empty array with no initial value");
            return value_undefined();
        }
        acc = vm_ta_get(vm, o, i);
        i += step;
    }
    i32 rm = gc_root_mark(&vm.heap);
    i32 seen = right ? (len - 1 - i) : i;
    while seen < len {
        gc_root(&vm.heap, acc);
        Value[4] cargs = { acc, vm_ta_get(vm, o, i), value_int(i), thisv };
        acc = vm_call_value(vm, fun, value_undefined(), &cargs[0], 4);
        gc_root_reset(&vm.heap, rm);
        if vm.has_pending { return value_undefined(); }
        i += step;
        seen++;
    }
    return acc;
}

private Value nat_ta_reduce(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return ta_reduce_impl(as_vm(vmp), thisv, args, argc, false);
}
private Value nat_ta_reduceright(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return ta_reduce_impl(as_vm(vmp), thisv, args, argc, true);
}

private Value nat_ta_iter_next(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsNative* me = value_as_native(callee);
    Value src = me.env0;
    i32 i = value_as_int(me.env1);
    JsObject* r = js_new_object(&vm.heap, vm.object_proto);
    vm_push(vm, value_cell(&r.head));
    JsObject* o = value_as_object(src);
    i32 len = ta_len(vm, o);
    if i >= len {
        js_set_prop(r, vm_atom(vm, "value"), value_undefined());
        js_set_prop(r, vm_atom(vm, "done"), value_bool(true));
    } else {
        me.env1 = value_int(i + 1);
        i32 kind = value_as_int(me.env2);
        Value elem = vm_ta_get(vm, o, i);
        Value outv = elem;
        if kind == 1 {
            outv = value_int(i);
        } else if kind == 2 {
            vm_push(vm, elem);
            JsObject* pair = js_new_array(&vm.heap, vm.array_proto);
            vm_push(vm, value_cell(&pair.head));
            js_array_set(pair, 0, value_int(i));
            js_array_set(pair, 1, elem);
            outv = value_cell(&pair.head);
            vm.sp -= 2;
        }
        js_set_prop(r, vm_atom(vm, "value"), outv);
        js_set_prop(r, vm_atom(vm, "done"), value_bool(false));
    }
    return vm_pop_ret(vm, value_cell(&r.head));
}

private Value make_ta_iterator(VM* vm, Value src, i32 kind) {
    i32 rm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, src);
    JsObject* it = js_new_object(&vm.heap, vm.object_proto);
    gc_root(&vm.heap, value_cell(&it.head));
    JsNative* nx = js_new_native(&vm.heap, &nat_ta_iter_next, "next");
    gc_barrier(&nx.head, src);
    nx.env0 = src;
    nx.env1 = value_int(0);
    nx.env2 = value_int(kind);
    js_set_prop(it, vm_atom(vm, "next"), value_cell(&nx.head));
    JsNative* si = js_new_native(&vm.heap, &nat_return_this, "[Symbol.iterator]");
    js_set_prop(it, vm_sym_iterator_id(vm), value_cell(&si.head));
    gc_root_reset(&vm.heap, rm);
    return value_cell(&it.head);
}

private Value nat_ta_values(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    if this_ta(vm, thisv) == null { return value_undefined(); }
    return make_ta_iterator(vm, thisv, 0);
}
private Value nat_ta_keys(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    if this_ta(vm, thisv) == null { return value_undefined(); }
    return make_ta_iterator(vm, thisv, 1);
}
private Value nat_ta_entries(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    if this_ta(vm, thisv) == null { return value_undefined(); }
    return make_ta_iterator(vm, thisv, 2);
}

// --- DataView ---------------------------------------------------------------

// Reads a value of `kind` from `base`, honouring endianness (native x64 is
// little-endian, so a big-endian read gathers the bytes reversed first).
private Value dv_read(u8* base, i32 kind, bool le) {
    i32 sz = ta_elem_size(kind);
    u8[8] tmp;
    for i32 i = 0; i < sz; i++ {
        *(&tmp[0] + i) = le ? *(base + i) : *(base + sz - 1 - i);
    }
    return ta_read(&tmp[0], kind);
}

private void dv_write(u8* base, i32 kind, f64 num, bool le) {
    i32 sz = ta_elem_size(kind);
    u8[8] tmp;
    ta_write(&tmp[0], kind, num);
    for i32 i = 0; i < sz; i++ {
        *(base + i) = le ? *(&tmp[0] + i) : *(&tmp[0] + sz - 1 - i);
    }
}

private Value nat_dataview_ctor(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value a0 = arg_at(args, argc, 0);
    if !is_arraybuffer(vm, a0) {
        vm_throw_error(vm, ERR_TYPE, "First argument to DataView constructor must be an ArrayBuffer");
        return value_undefined();
    }
    JsObject* ab = value_as_object(a0);
    i32 ablen = ab_len(vm, ab);
    i32 boff = argc > 1 ? to_int_arg(arg_at(args, argc, 1)) : 0;
    if boff < 0 { boff = 0; }
    i32 blen;
    if argc > 2 && !value_is_undefined(arg_at(args, argc, 2)) {
        blen = to_int_arg(arg_at(args, argc, 2));
    } else {
        blen = ablen - boff;
    }
    if blen < 0 { blen = 0; }
    i32 rm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, a0);
    JsObject* dv = js_new_object(&vm.heap, vm.dataview_proto);
    gc_root(&vm.heap, value_cell(&dv.head));
    GcBytes* gb = value_as_bytes(*(ab.elems));
    js_array_set(dv, 0, value_cell(&gb.head));
    props_set_desc(&dv.props, vm.atom_ta_off, value_int(boff), 0);
    props_set_desc(&dv.props, vm.atom_ta_len, value_int(blen), 0);
    props_set_desc(&dv.props, bi_atom(vm, "%tabuf"), value_cell(&ab.head), 0);
    gc_root_reset(&vm.heap, rm);
    return value_cell(&dv.head);   // buffer/byteOffset/byteLength are getters
}

private Value nat_dv_get_buffer(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    if !is_dataview(vm, thisv) { return value_undefined(); }
    Value* p = props_get(&value_as_object(thisv).props, bi_atom(vm, "%tabuf"));
    return p == null ? value_undefined() : *p;
}

private Value nat_dv_get_bytelength(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    if !is_dataview(vm, thisv) { return value_undefined(); }
    return value_int(ta_len(vm, value_as_object(thisv)));
}

private Value nat_dv_get_byteoffset(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    if !is_dataview(vm, thisv) { return value_undefined(); }
    return value_int(ta_off(vm, value_as_object(thisv)));
}

private Value nat_dv_get(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    if !is_dataview(vm, thisv) {
        vm_throw_error(vm, ERR_TYPE, "Method DataView.prototype.get called on incompatible receiver");
        return value_undefined();
    }
    JsObject* dv = value_as_object(thisv);
    i32 kind = value_as_int(value_as_native(callee).env0);
    i32 sz = ta_elem_size(kind);
    i32 off = to_int_arg(arg_at(args, argc, 0));
    bool le = kind <= 2 ? false : js_truthy(arg_at(args, argc, 1));
    i32 len = ta_len(vm, dv);
    if off < 0 || off + sz > len {
        vm_throw_error(vm, ERR_RANGE, "Offset is outside the bounds of the DataView");
        return value_undefined();
    }
    GcBytes* gb = value_as_bytes(*(dv.elems));
    return dv_read(gb_data(gb) + ta_off(vm, dv) + off, kind, le);
}

private Value nat_dv_set(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    if !is_dataview(vm, thisv) {
        vm_throw_error(vm, ERR_TYPE, "Method DataView.prototype.set called on incompatible receiver");
        return value_undefined();
    }
    JsObject* dv = value_as_object(thisv);
    i32 kind = value_as_int(value_as_native(callee).env0);
    i32 sz = ta_elem_size(kind);
    i32 off = to_int_arg(arg_at(args, argc, 0));
    f64 num = js_to_number(arg_at(args, argc, 1));
    bool le = kind <= 2 ? false : js_truthy(arg_at(args, argc, 2));
    i32 len = ta_len(vm, dv);
    if off < 0 || off + sz > len {
        vm_throw_error(vm, ERR_RANGE, "Offset is outside the bounds of the DataView");
        return value_undefined();
    }
    GcBytes* gb = value_as_bytes(*(dv.elems));
    dv_write(gb_data(gb) + ta_off(vm, dv) + off, kind, num, le);
    return value_undefined();
}

private void dv_get(VM* vm, str name, i32 kind) {
    JsNative* n = js_new_native(&vm.heap, &nat_dv_get, name);
    n.env0 = value_int(kind);
    props_set_desc(&vm.dataview_proto.props, bi_atom(vm, name), value_cell(&n.head), METHOD_ATTRS);
}

private void dv_set_m(VM* vm, str name, i32 kind) {
    JsNative* n = js_new_native(&vm.heap, &nat_dv_set, name);
    n.env0 = value_int(kind);
    props_set_desc(&vm.dataview_proto.props, bi_atom(vm, name), value_cell(&n.head), METHOD_ATTRS);
}

private void dataview_install(VM* vm) {
    vm.dataview_proto = js_new_object(&vm.heap, vm.object_proto);
    JsNative* ctor = def_global_fn(vm, "DataView", &nat_dataview_ctor);
    props_set_desc(&ctor.props, vm.atom_prototype, value_cell(&vm.dataview_proto.head), 0);
    link_ctor(vm, vm.dataview_proto, ctor);
    def_tag(vm, vm.dataview_proto, "DataView");
    def_accessor(vm, vm.dataview_proto, "buffer", &nat_dv_get_buffer);
    def_accessor(vm, vm.dataview_proto, "byteLength", &nat_dv_get_bytelength);
    def_accessor(vm, vm.dataview_proto, "byteOffset", &nat_dv_get_byteoffset);
    dv_get(vm, "getInt8", 0);    dv_set_m(vm, "setInt8", 0);
    dv_get(vm, "getUint8", 1);   dv_set_m(vm, "setUint8", 1);
    dv_get(vm, "getInt16", 3);   dv_set_m(vm, "setInt16", 3);
    dv_get(vm, "getUint16", 4);  dv_set_m(vm, "setUint16", 4);
    dv_get(vm, "getInt32", 5);   dv_set_m(vm, "setInt32", 5);
    dv_get(vm, "getUint32", 6);  dv_set_m(vm, "setUint32", 6);
    dv_get(vm, "getFloat32", 7); dv_set_m(vm, "setFloat32", 7);
    dv_get(vm, "getFloat64", 8); dv_set_m(vm, "setFloat64", 8);
}

// Installs one concrete typed-array constructor (e.g. Uint8Array), whose
// prototype chains to the shared %TypedArray% prototype.
private void install_one_ta(VM* vm, i32 kind, str name) {
    JsObject* proto = js_new_object(&vm.heap, vm.ta_proto);
    vm.ta_protos[kind] = proto;
    JsNative* ctor = js_new_native(&vm.heap, &nat_ta_ctor, name);
    ctor.env0 = value_int(kind);
    vm_set_global(vm, name, value_cell(&ctor.head));
    props_set_desc(&ctor.props, vm.atom_prototype, value_cell(&proto.head), 0);
    link_ctor(vm, proto, ctor);
    def_tag(vm, proto, name);
    num_const(vm, ctor, "BYTES_PER_ELEMENT", cast(f64, ta_elem_size(kind)));
    def_value(vm, proto, "BYTES_PER_ELEMENT", value_int(ta_elem_size(kind)));
    JsNative* fromn = js_new_native(&vm.heap, &nat_ta_from, "from");
    fromn.env0 = value_int(kind);
    props_set_desc(&ctor.props, bi_atom(vm, "from"), value_cell(&fromn.head), METHOD_ATTRS);
    JsNative* ofn = js_new_native(&vm.heap, &nat_ta_of, "of");
    ofn.env0 = value_int(kind);
    props_set_desc(&ctor.props, bi_atom(vm, "of"), value_cell(&ofn.head), METHOD_ATTRS);
}

private void typedarray_install(VM* vm) {
    // ArrayBuffer
    vm.arraybuffer_proto = js_new_object(&vm.heap, vm.object_proto);
    def_tag(vm, vm.arraybuffer_proto, "ArrayBuffer");
    JsNative* abctor = def_global_fn(vm, "ArrayBuffer", &nat_arraybuffer_ctor);
    props_set_desc(&abctor.props, vm.atom_prototype, value_cell(&vm.arraybuffer_proto.head), 0);
    link_ctor(vm, vm.arraybuffer_proto, abctor);
    def_static(vm, abctor, "isView", &nat_ab_isview);
    def_method(vm, vm.arraybuffer_proto, "slice", &nat_ab_slice);
    def_accessor(vm, vm.arraybuffer_proto, "byteLength", &nat_ab_get_bytelength);

    // %TypedArray%.prototype: the shared method set for every kind.
    vm.ta_proto = js_new_object(&vm.heap, vm.object_proto);
    def_accessor(vm, vm.ta_proto, "length", &nat_ta_get_length);
    def_accessor(vm, vm.ta_proto, "byteLength", &nat_ta_get_bytelength);
    def_accessor(vm, vm.ta_proto, "byteOffset", &nat_ta_get_byteoffset);
    def_accessor(vm, vm.ta_proto, "buffer", &nat_ta_get_buffer);
    def_method(vm, vm.ta_proto, "set", &nat_ta_set_meth);
    def_method(vm, vm.ta_proto, "subarray", &nat_ta_subarray);
    def_method(vm, vm.ta_proto, "slice", &nat_ta_slice);
    def_method(vm, vm.ta_proto, "fill", &nat_ta_fill);
    def_method(vm, vm.ta_proto, "join", &nat_ta_join);
    def_method(vm, vm.ta_proto, "indexOf", &nat_ta_indexof);
    def_method(vm, vm.ta_proto, "lastIndexOf", &nat_ta_lastindexof);
    def_method(vm, vm.ta_proto, "includes", &nat_ta_includes);
    def_method(vm, vm.ta_proto, "forEach", &nat_ta_foreach);
    def_method(vm, vm.ta_proto, "map", &nat_ta_map);
    def_method(vm, vm.ta_proto, "filter", &nat_ta_filter);
    def_method(vm, vm.ta_proto, "reduce", &nat_ta_reduce);
    def_method(vm, vm.ta_proto, "reduceRight", &nat_ta_reduceright);
    def_method(vm, vm.ta_proto, "find", &nat_ta_find);
    def_method(vm, vm.ta_proto, "findIndex", &nat_ta_findindex);
    def_method(vm, vm.ta_proto, "findLast", &nat_ta_findlast);
    def_method(vm, vm.ta_proto, "findLastIndex", &nat_ta_findlastindex);
    def_method(vm, vm.ta_proto, "some", &nat_ta_some);
    def_method(vm, vm.ta_proto, "every", &nat_ta_every);
    def_method(vm, vm.ta_proto, "at", &nat_ta_at);
    def_method(vm, vm.ta_proto, "reverse", &nat_ta_reverse);
    def_method(vm, vm.ta_proto, "sort", &nat_ta_sort);
    def_method(vm, vm.ta_proto, "copyWithin", &nat_ta_copywithin);
    def_method(vm, vm.ta_proto, "keys", &nat_ta_keys);
    def_method(vm, vm.ta_proto, "values", &nat_ta_values);
    def_method(vm, vm.ta_proto, "entries", &nat_ta_entries);
    def_method(vm, vm.ta_proto, "toString", &nat_ta_tostring);
    JsNative* si = js_new_native(&vm.heap, &nat_ta_values, "[Symbol.iterator]");
    props_set_desc(&vm.ta_proto.props, vm_sym_iterator_id(vm), value_cell(&si.head), METHOD_ATTRS);

    install_one_ta(vm, 0, "Int8Array");
    install_one_ta(vm, 1, "Uint8Array");
    install_one_ta(vm, 2, "Uint8ClampedArray");
    install_one_ta(vm, 3, "Int16Array");
    install_one_ta(vm, 4, "Uint16Array");
    install_one_ta(vm, 5, "Int32Array");
    install_one_ta(vm, 6, "Uint32Array");
    install_one_ta(vm, 7, "Float32Array");
    install_one_ta(vm, 8, "Float64Array");
    install_one_ta(vm, 9, "BigInt64Array");
    install_one_ta(vm, 10, "BigUint64Array");

    dataview_install(vm);
}

// --- net (TCP sockets) ------------------------------------------------------
//
// Thin native primitives over the net library's non-blocking layer; all
// protocol logic (events, write
// queue, backpressure) lives in the JS `net` module (src/node_net.mc).
// The reactor calls net_reactor_dispatch for each ready handle, which
// simply hands off to the JS owner's __onReady(revents).

private void net_reactor_dispatch(VM* vm, i32 idx, i16 revents) {
    Value owner = vm_handle_owner(vm, idx);
    if !value_is_object(owner) { return; }
    Value m = value_undefined();
    if !vm_get_prop_value(vm, owner, bi_atom(vm, "__onReady"), &m) { return; }
    if !value_is_callable(m) { return; }
    i32 rm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, owner);
    Value[1] a = { value_int(cast(i32, revents)) };
    ignore vm_call_value(vm, m, owner, &a[0], 1);
    gc_root_reset(&vm.heap, rm);
}

// host string -> IPv4 (network order); empty/"0.0.0.0" = INADDR_ANY for a
// bind, loopback for a connect. 0 means resolution failed.
private u32 net_host_to_ip(VM* vm, Value hostv, bool for_bind) {
    if !value_is_string(hostv) { return for_bind ? cast(u32, 0) : NET_LOOPBACK_BE; }
    str h = sview(hostv);
    if h.len == 0 || str_equal(h, "0.0.0.0") { return for_bind ? cast(u32, 0) : NET_LOOPBACK_BE; }
    u8[256] cbuf;
    i32 n = h.len < 255 ? h.len : 255;
    for i32 i = 0; i < n; i++ { cbuf[i] = *(h.data + i); }
    cbuf[n] = 0;
    return net_resolve4(&cbuf[0]);
}

private Value nat_net_connect(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    u32 ip = net_host_to_ip(vm, arg_at(args, argc, 0), false);
    if ip == 0 { return value_int(-1); }
    i32 port = to_int_arg(arg_at(args, argc, 1));
    i64 fd = net_connect_start(ip, cast(u16, port));
    if fd == -1 { return value_int(-1); }
    i32 id = vm_handle_add(vm, fd, 0, value_undefined());
    vm_handle_set_interest(vm, id, NET_POLLOUT);
    return value_int(id);
}

private Value nat_net_listen(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 port = to_int_arg(arg_at(args, argc, 0));
    u32 bind_ip = net_host_to_ip(vm, arg_at(args, argc, 1), true);
    i64 fd = net_nb_listen4(bind_ip, cast(u16, port));
    if fd == -1 { return value_int(-1); }
    i32 id = vm_handle_add(vm, fd, 0, value_undefined());
    vm_handle_set_interest(vm, id, NET_POLLIN);
    return value_int(id);
}

private Value nat_net_accept(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i64 lfd = vm_handle_fd(vm, to_int_arg(arg_at(args, argc, 0)));
    if lfd < 0 { return value_int(-1); }
    i64 afd = net_try_accept(lfd);
    if afd < 0 { return value_int(-1); }
    i32 nid = vm_handle_add(vm, afd, 0, value_undefined());
    vm_handle_set_interest(vm, nid, NET_POLLIN);
    return value_int(nid);
}

private Value nat_net_recv(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i64 fd = vm_handle_fd(vm, to_int_arg(arg_at(args, argc, 0)));
    if fd < 0 { return value_int(-1); }
    noinit u8[16384] buf;
    i32 n = net_try_recv(fd, &buf[0], 16384);
    if n > 0 { return buf_from_bytes(vm, &buf[0], n); }
    if n == 0 { return value_int(0); }            // clean EOF
    if n == NET_WOULDBLOCK { return value_null(); }
    return value_int(-1);                          // error
}

private Value nat_net_send(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i64 fd = vm_handle_fd(vm, to_int_arg(arg_at(args, argc, 0)));
    Value bufv = arg_at(args, argc, 1);
    i32 off = to_int_arg(arg_at(args, argc, 2));
    if fd < 0 || !value_is_object(bufv) { return value_int(NET_ERR); }
    JsObject* o = value_as_object(bufv);
    i32 len;
    u8* p = buf_ptr(o, &len);
    if off < 0 { off = 0; }
    if off >= len { return value_int(0); }
    // a view's bytes go to the socket as they are; the socket takes what it
    // can and the caller comes back for the rest
    if p != null { return value_int(net_try_send(fd, p + off, len - off)); }
    i32 chunk = len - off;
    if chunk > 16384 { chunk = 16384; }
    noinit u8[16384] tmp;
    for i32 i = 0; i < chunk; i++ { tmp[i] = cast(u8, buf_byte(o, off + i)); }
    return value_int(net_try_send(fd, &tmp[0], chunk));
}

// __net_send2(id, a, aoff, b): the rest of `a` and all of `b` in one send,
// which is a frame's header and payload written between cork() and
// uncork(). Both are gathered on the stack; a pair too large for that is
// refused with -3 and the caller falls back to joining them.
private Value nat_net_send2(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i64 fd = vm_handle_fd(vm, to_int_arg(arg_at(args, argc, 0)));
    Value av = arg_at(args, argc, 1);
    i32 aoff = to_int_arg(arg_at(args, argc, 2));
    Value bv = arg_at(args, argc, 3);
    if fd < 0 || !is_bytes_like(av) || !is_bytes_like(bv) { return value_int(NET_ERR); }
    i32 an;
    i32 bn;
    u8* ap = buf_ptr(value_as_object(av), &an);
    u8* bp = buf_ptr(value_as_object(bv), &bn);
    if ap == null || bp == null { return value_int(-3); }
    if aoff < 0 { aoff = 0; }
    if aoff > an { aoff = an; }
    i32 arest = an - aoff;
    if arest + bn > 65536 { return value_int(-3); }
    noinit u8[65536] tmp;
    if arest > 0 { memcpy(&tmp[0], ap + aoff, cast(i64, arest)); }
    if bn > 0 { memcpy(&tmp[arest], bp, cast(i64, bn)); }
    return value_int(net_try_send(fd, &tmp[0], arest + bn));
}

// Read and write interest are set independently, so a paused socket stays
// paused while its writes drain and a draining socket keeps reading.
private Value nat_net_want_write(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 id = to_int_arg(arg_at(args, argc, 0));
    bool want = js_truthy(arg_at(args, argc, 1));
    i16 keep = cast(i16, vm_handle_interest(vm, id) & NET_POLLIN);
    vm_handle_set_interest(vm, id, want ? cast(i16, keep | NET_POLLOUT) : keep);
    return value_undefined();
}

private Value nat_net_want_read(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 id = to_int_arg(arg_at(args, argc, 0));
    bool want = js_truthy(arg_at(args, argc, 1));
    i16 keep = cast(i16, vm_handle_interest(vm, id) & NET_POLLOUT);
    vm_handle_set_interest(vm, id, want ? cast(i16, keep | NET_POLLIN) : keep);
    return value_undefined();
}

// Half-close: stop sending, keep reading. end() needs this, or a peer that
// replies after our FIN is talking to a socket that is already gone. The
// net library carries it on every target that has sockets at all, so this
// is one call rather than a chain of them.
when os(android) {
    private extern "libc.so" i32 shutdown(i32 s, i32 how);
    private i32 net_shutdown_send(i64 fd) { return shutdown(cast(i32, fd), 1); }
}
else {
    private i32 net_shutdown_send(i64 fd) { return net_shutdown_write(fd); }
}

private Value nat_net_shutdown(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i64 fd = vm_handle_fd(vm, to_int_arg(arg_at(args, argc, 0)));
    if fd >= 0 { ignore net_shutdown_send(fd); }
    return value_undefined();
}

private Value nat_net_close(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 id = to_int_arg(arg_at(args, argc, 0));
    i64 fd = vm_handle_fd(vm, id);
    // The descriptor leaves the poller before it is closed: on Windows a
    // closed one would stay in the list.
    vm_handle_set_interest(vm, id, 0);
    if fd >= 0 { net_fd_close(fd); }
    vm_handle_close(vm, id);
    vm_handle_unref(vm, id);
    return value_undefined();
}

private Value nat_net_connect_result(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i64 fd = vm_handle_fd(vm, to_int_arg(arg_at(args, argc, 0)));
    if fd < 0 { return value_int(NET_ERR); }
    return value_int(net_connect_result(fd));
}

private Value nat_net_set_owner(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    vm_handle_set_owner(vm, to_int_arg(arg_at(args, argc, 0)), arg_at(args, argc, 1));
    return value_undefined();
}

private Value nat_net_port(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i64 fd = vm_handle_fd(vm, to_int_arg(arg_at(args, argc, 0)));
    if fd < 0 { return value_int(0); }
    return value_int(cast(i32, net_fd_port(fd)));
}

private Value nat_net_ref(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 id = to_int_arg(arg_at(args, argc, 0));
    if js_truthy(arg_at(args, argc, 1)) { vm_handle_ref(vm, id); } else { vm_handle_unref(vm, id); }
    return value_undefined();
}

// --- TLS (https) ------------------------------------------------------------
//
// A TLS session (src/tls_native.mc) is stashed on the handle's ext pointer.
// The JS TLSSocket calls these from its __onReady, the same dispatch path
// as plain sockets.

private i32 hex2(u8 c) {
    if c >= '0' && c <= '9' { return cast(i32, c) - '0'; }
    if c >= 'a' && c <= 'f' { return cast(i32, c) - 'a' + 10; }
    if c >= 'A' && c <= 'F' { return cast(i32, c) - 'A' + 10; }
    return 0;
}

private Value nat_tls_pin_ecdsa(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    Value hv = arg_at(args, argc, 0);
    if !value_is_string(hv) { return value_undefined(); }
    str h = sview(hv);
    if h.len < 64 { return value_undefined(); }
    u8[32] pin;
    for i32 i = 0; i < 32; i++ {
        pin[i] = cast(u8, (hex2(*(h.data + i * 2)) << 4) | hex2(*(h.data + i * 2 + 1)));
    }
    tls_set_ecdsa_pin(&pin[0]);
    return value_undefined();
}

private Value nat_tls_connect(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    u32 ip = net_host_to_ip(vm, arg_at(args, argc, 0), false);
    if ip == 0 { return value_int(-1); }
    i32 port = to_int_arg(arg_at(args, argc, 1));
    i64 fd = net_connect_start(ip, cast(u16, port));
    if fd == -1 { return value_int(-1); }
    Value sniv = arg_at(args, argc, 2);
    u8[256] sni;
    bool has_sni = value_is_string(sniv);
    if has_sni {
        str h = sview(sniv);
        i32 n = h.len < 255 ? h.len : 255;
        for i32 i = 0; i < n; i++ { sni[i] = *(h.data + i); }
        sni[n] = 0;
    }
    bool insecure = js_truthy(arg_at(args, argc, 3));
    TlsSession* s = tls_session_new(has_sni ? &sni[0] : null, insecure);
    if s == null { net_fd_close(fd); return value_int(-1); }
    i32 id = vm_handle_add(vm, fd, 0, value_undefined());
    vm_handle_set_interest(vm, id, cast(i16, NET_POLLIN | NET_POLLOUT));
    vm_handle_set_ext(vm, id, cast(void*, s));
    return value_int(id);
}

private Value nat_tls_pump(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 id = to_int_arg(arg_at(args, argc, 0));
    i64 fd = vm_handle_fd(vm, id);
    TlsSession* s = cast(TlsSession*, vm_handle_ext(vm, id));
    if s == null || fd < 0 { return value_int(TLS_ERR); }
    // A paused owner only flushes: nothing is read from the socket, so the
    // peer's writes back up onto the peer, which is what pausing is for.
    bool paused = js_truthy(arg_at(args, argc, 1));
    i32 flags = 0;
    if paused {
        if !tls_flush_out(s, fd) { flags = TLS_ERR; }
        else if tls_wants_write(s) { flags = TLS_WANT_WRITE; }
    } else {
        flags = tls_pump(s, fd);
    }
    i16 mask = paused ? cast(i16, 0) : NET_POLLIN;
    if (flags & TLS_WANT_WRITE) != 0 { mask = cast(i16, mask | NET_POLLOUT); }
    vm_handle_set_interest(vm, id, mask);
    return value_int(flags);
}

private Value nat_tls_read(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 id = to_int_arg(arg_at(args, argc, 0));
    TlsSession* s = cast(TlsSession*, vm_handle_ext(vm, id));
    if s == null { return value_null(); }
    // straight into the Buffer that is handed out, up to 64 KB a call
    i32 avail = tls_available(s);
    if avail <= 0 { return value_null(); }
    if avail > 65536 { avail = 65536; }
    // not zeroed: tls_read fills all `avail` bytes
    JsObject* b = buf_new_raw(vm, avail);
    i32 cap;
    u8* p = ta_bytes(b, &cap);
    if p == null || tls_read(s, p, avail) != avail { return value_null(); }
    return value_cell(&b.head);
}

private Value nat_tls_write(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 id = to_int_arg(arg_at(args, argc, 0));
    i64 fd = vm_handle_fd(vm, id);
    TlsSession* s = cast(TlsSession*, vm_handle_ext(vm, id));
    Value bufv = arg_at(args, argc, 1);
    i32 off = to_int_arg(arg_at(args, argc, 2));
    if s == null || fd < 0 || !value_is_object(bufv) { return value_int(NET_ERR); }
    JsObject* o = value_as_object(bufv);
    i32 len;
    u8* p = buf_ptr(o, &len);
    if off < 0 { off = 0; }
    if off >= len { return value_int(0); }
    // one record's worth at a time keeps the ciphertext queue bounded
    i32 chunk = len - off;
    if chunk > 16384 { chunk = 16384; }
    noinit u8[16384] tmp;
    if p == null {
        for i32 i = 0; i < chunk; i++ { tmp[i] = cast(u8, buf_byte(o, off + i)); }
        p = &tmp[0];
        off = 0;
    }
    if !tls_write(s, fd, p + off, chunk) { return value_int(NET_ERR); }
    // ciphertext the socket did not take waits for it to become writable
    if tls_wants_write(s) {
        vm_handle_set_interest(vm, id, cast(i16, vm_handle_interest(vm, id) | NET_POLLOUT));
    }
    return value_int(chunk);
}

private Value nat_tls_shutdown(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 id = to_int_arg(arg_at(args, argc, 0));
    i64 fd = vm_handle_fd(vm, id);
    TlsSession* s = cast(TlsSession*, vm_handle_ext(vm, id));
    if s == null || fd < 0 { return value_bool(false); }
    bool ok = tls_shutdown(s, fd);
    if ok && tls_wants_write(s) {
        vm_handle_set_interest(vm, id, cast(i16, vm_handle_interest(vm, id) | NET_POLLOUT));
    }
    return value_bool(ok);
}

private Value nat_tls_pending(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    TlsSession* s = cast(TlsSession*, vm_handle_ext(vm, to_int_arg(arg_at(args, argc, 0))));
    return value_int(s == null ? 0 : tls_pending(s));
}

private Value nat_tls_close(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 id = to_int_arg(arg_at(args, argc, 0));
    TlsSession* s = cast(TlsSession*, vm_handle_ext(vm, id));
    if s != null { tls_session_free(s); vm_handle_set_ext(vm, id, null); }
    i64 fd = vm_handle_fd(vm, id);
    vm_handle_set_interest(vm, id, 0);
    if fd >= 0 { net_fd_close(fd); }
    vm_handle_close(vm, id);
    vm_handle_unref(vm, id);
    return value_undefined();
}

private Value nat_tls_established(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    TlsSession* s = cast(TlsSession*, vm_handle_ext(vm, to_int_arg(arg_at(args, argc, 0))));
    return value_bool(s != null && tls_established(s));
}

// Human-readable reason when the handshake failed on certificate
// validation; null for transport-level failures.
private Value nat_tls_verify_error(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    TlsSession* s = cast(TlsSession*, vm_handle_ext(vm, to_int_arg(arg_at(args, argc, 0))));
    if s == null { return value_null(); }
    i32 code = tls_chain_error(s);
    if code == 0 { return value_null(); }
    return new_str(vm, tls_chain_err_str(code));
}

// Why the handshake failed, as text. An alert names itself and says which side
// raised it, since "the peer rejected us" and "we rejected the peer" are very
// different things to debug; anything else is reported by number.
private Value nat_tls_error_text(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    TlsSession* s = cast(TlsSession*, vm_handle_ext(vm, to_int_arg(arg_at(args, argc, 0))));
    if s == null { return value_null(); }
    i32 code = tls_error_code(s);
    if code == 0 { return value_null(); }
    if code == TLS_ERR_NOT_TLS {
        return new_str(vm, "peer is not speaking TLS (a plain HTTP request on an HTTPS port?)");
    }
    if code == TLS_ERR_READ { return new_str(vm, "read EIO"); }
    if code >= 512 {
        using string internal = format("internal error {}", code);
        return new_str(vm, internal);
    }
    str who = "alert sent: ";
    if code >= 256 { who = "peer alert: "; }
    using string alert = str_concat(who, tls_alert_str(code % 256));
    return new_str(vm, alert);
}

// The node-style error code for a failed handshake, or null. Only the cases an
// application would branch on are named; everything else is a message.
private Value nat_tls_error_name(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    TlsSession* s = cast(TlsSession*, vm_handle_ext(vm, to_int_arg(arg_at(args, argc, 0))));
    if s == null { return value_null(); }
    if tls_error_code(s) == TLS_ERR_NOT_TLS { return new_str(vm, "ERR_SSL_HTTP_REQUEST"); }
    if tls_error_code(s) == TLS_ERR_READ { return new_str(vm, "EIO"); }
    return value_null();
}

// True while outbound ciphertext is still queued: an ending socket must wait
// for it to drain before closing so the response is not truncated.
private Value nat_tls_wants_write(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    TlsSession* s = cast(TlsSession*, vm_handle_ext(vm, to_int_arg(arg_at(args, argc, 0))));
    return value_bool(s != null && tls_wants_write(s));
}

// Copy up to `cap` bytes out of a JS Buffer or typed array into `out`.
// Returns the count, or -1 if the value is not byte-like or overflows `cap`.
private i32 tls_js_bytes(VM* vm, Value bufv, u8* out, i32 cap) {
    if !value_is_object(bufv) { return 0 - 1; }
    JsObject* o = value_as_object(bufv);
    i32 len;
    u8* p = buf_ptr(o, &len);
    if len > cap { return 0 - 1; }
    if p != null { if len > 0 { memcpy(out, p, cast(i64, len)); } return len; }
    for i32 i = 0; i < len; i++ { *(out + i) = cast(u8, buf_byte(o, i)); }
    return len;
}

// __tls_server_ctx(certs, keyDer): build a shared server context from a
// certificate chain (an array of DER buffers, leaf first) and its private key.
// A single buffer is accepted too, for a certificate that needs no chain.
// Returns a registry id, or -1 for a bad/unsupported key or chain.
private Value nat_tls_server_ctx(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    u8[16384] blob;
    i32[TLS_SERVER_CHAIN_MAX] lens;
    i32 n = 0;
    i32 used = 0;
    Value cv = arg_at(args, argc, 0);
    // a single certificate is a Buffer; a chain is a plain array of them
    bool is_chain = value_is_array(cv);
    if is_chain {
        JsObject* a = value_as_object(cv);
        if a.elen > TLS_SERVER_CHAIN_MAX { return value_int(-1); }
        for i32 i = 0; i < a.elen; i++ {
            i32 got = tls_js_bytes(vm, js_array_get(a, i), &blob[used], 16384 - used);
            if got <= 0 { return value_int(-1); }
            lens[n] = got;
            used += got;
            n++;
        }
    } else {
        i32 got = tls_js_bytes(vm, cv, &blob[0], 16384);
        if got <= 0 { return value_int(-1); }
        lens[0] = got;
        used = got;
        n = 1;
    }
    u8[2048] key;
    i32 klen = tls_js_bytes(vm, arg_at(args, argc, 1), &key[0], 2048);
    if klen < 0 { return value_int(-1); }
    i32 id = tls_server_ctx_new(&blob[0], &lens[0], n, &key[0], cast(u64, klen));
    return value_int(id);
}

// __tls_server_wrap(handleId, ctxId): install a server TLS session on an
// already-accepted fd handle. The caller then re-owns the handle to a
// TLSSocket so the reactor pumps TLS instead of plain net.
private Value nat_tls_server_wrap(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 id = to_int_arg(arg_at(args, argc, 0));
    i32 ctx_id = to_int_arg(arg_at(args, argc, 1));
    if vm_handle_fd(vm, id) < 0 { return value_int(-1); }
    TlsSession* s = tls_server_session_new(ctx_id);
    if s == null { return value_int(-1); }
    vm_handle_set_ext(vm, id, cast(void*, s));
    vm_handle_set_interest(vm, id, cast(i16, NET_POLLIN));
    return value_int(0);
}

// __tls_server_ctx_free(ctxId): release a server context on server.close.
private Value nat_tls_server_ctx_free(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    tls_server_ctx_free(to_int_arg(arg_at(args, argc, 0)));
    return value_undefined();
}

// --- HTTP/1.1 heads, for the http module ------------------------------------
//
// The byte scans and string building of a request head and a response head,
// which as JavaScript were most of the work of answering a small request.
// The parse and the format return undefined for what they leave to the
// module's JavaScript: a head with a byte outside ASCII, a header named
// __proto__, a header value other than a string or a number.

// __http_head_end(buf, from): the offset of the CR LF CR LF that ends a
// head, searching from `from`, or -1.
private Value nat_http_head_end(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    Value bv = arg_at(args, argc, 0);
    if !is_bytes_like(bv) { return value_undefined(); }
    i32 n;
    u8* p = buf_ptr(value_as_object(bv), &n);
    if p == null { return value_undefined(); }
    i32 i = to_int_arg(arg_at(args, argc, 1));
    if i < 0 { i = 0; }
    while i + 3 < n {
        // the fourth byte first: anything but LF moves the search on by
        // up to four
        u8 c = *(p + i + 3);
        if c != cast(u8, 10) {
            i += c == cast(u8, 13) ? 1 : 4;
            continue;
        }
        if *(p + i) == cast(u8, 13) && *(p + i + 1) == cast(u8, 10) && *(p + i + 2) == cast(u8, 13) {
            return value_number(cast(f64, i));
        }
        i++;
    }
    return value_number(-1.0);
}

private bool http_space(u8 c) {
    return c == cast(u8, 32) || (c >= cast(u8, 9) && c <= cast(u8, 13));
}

// The ASCII whitespace that String.prototype.trim removes, off both ends.
private str http_trim(str t) {
    i32 a = 0;
    i32 b = t.len;
    while a < b && http_space(*(t.data + a)) { a++; }
    while b > a && http_space(*(t.data + b - 1)) { b--; }
    return str_from(t.data + a, b - a);
}

// "__proto__" in any case: as a property name it would set the prototype.
private bool http_is_proto(str k) {
    str want = "__proto__";
    if k.len != want.len { return false; }
    for i32 i = 0; i < k.len; i++ {
        u8 c = *(k.data + i);
        if c >= cast(u8, 65) && c <= cast(u8, 90) { c = cast(u8, c + 32); }
        if c != *(want.data + i) { return false; }
    }
    return true;
}

// The next line of p[*at, end), which ends at CR LF or at `end`; *at moves
// past it.
private str http_line(u8* p, i32 end, i32* at) {
    i32 a = *at;
    i32 i = a;
    while i < end {
        if *(p + i) == cast(u8, 13) && i + 1 < end && *(p + i + 1) == cast(u8, 10) {
            *at = i + 2;
            return str_from(p + a, i - a);
        }
        i++;
    }
    *at = end + 2;
    return str_from(p + a, end - a);
}

private void http_set(VM* vm, Value obj, str name, Value v) {
    vm_push(vm, v);
    props_set_desc(&value_as_object(obj).props, bi_atom(vm, name), v, PROP_DEFAULT);
    vm_pop(vm);
}

// What a request head says about the request, as the http module's
// headFacts computes it: a Content-Length; a Transfer-Encoding, and whether
// its last coding is chunked; whether the connection stays (Connection
// without "close", and on HTTP/1.0 with "keep-alive"); an upgrade (an
// Upgrade header and "upgrade" in Connection); HTTP/1.0.
const i32 HTTP_F_LENGTH = 1;
const i32 HTTP_F_CODING = 2;
const i32 HTTP_F_CHUNKED = 4;
const i32 HTTP_F_KEEP = 8;
const i32 HTTP_F_UPGRADE = 16;
const i32 HTTP_F_HTTP10 = 32;

// True when `hay`, lowercased, contains `needle` (lowercase ASCII).
private bool http_contains_ci(str hay, str needle) {
    for i32 i = 0; i + needle.len <= hay.len; i++ {
        bool same = true;
        for i32 j = 0; j < needle.len; j++ {
            u8 c = *(hay.data + i + j);
            if c >= cast(u8, 65) && c <= cast(u8, 90) { c = cast(u8, c + 32); }
            if c != *(needle.data + j) { same = false; break; }
        }
        if same { return true; }
    }
    return false;
}

// The text of header `name` in the headers object, or none (false).
private bool http_header_text(VM* vm, JsObject* h, str name, str* out) {
    Value* v = props_get(&h.props, bi_atom(vm, name));
    if v == null || !value_is_string(*v) { return false; }
    *out = sview(*v);
    return true;
}

private i32 http_head_facts(VM* vm, JsObject* h, str version) {
    i32 f = 0;
    str t;
    if props_get(&h.props, bi_atom(vm, "content-length")) != null { f = f | HTTP_F_LENGTH; }
    if http_header_text(vm, h, "transfer-encoding", &t) {
        f = f | HTTP_F_CODING;
        // the last of the comma-separated codings, trimmed
        i32 comma = t.len;
        while comma > 0 && *(t.data + comma - 1) != cast(u8, 44) { comma--; }
        str last = http_trim(str_from(t.data + comma, t.len - comma));
        if last.len == 7 && http_contains_ci(last, "chunked") { f = f | HTTP_F_CHUNKED; }
    }
    str conn = "";
    ignore http_header_text(vm, h, "connection", &conn);
    bool http10 = str_equal(version, "1.0");
    if http10 { f = f | HTTP_F_HTTP10; }
    if !http_contains_ci(conn, "close") && (!http10 || http_contains_ci(conn, "keep-alive")) { f = f | HTTP_F_KEEP; }
    if props_get(&h.props, bi_atom(vm, "upgrade")) != null && http_contains_ci(conn, "upgrade") {
        f = f | HTTP_F_UPGRADE;
    }
    return f;
}

// __http_parse_head(buf, end, msg): the request line and the header lines
// in buf[0, end) into msg.method, msg.url, msg.httpVersion and
// msg.headers. The request line splits at spaces; the version is what
// follows the first '/' of its third word, 1.1 when that is absent or
// empty. Header names are trimmed and lowercased and values trimmed; a
// repeated header's values join with ", ", except Set-Cookie, whose values
// form an array. The HTTP_F_* facts, or undefined with msg untouched.
private Value nat_http_parse_head(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value bv = arg_at(args, argc, 0);
    Value msgv = arg_at(args, argc, 2);
    if !is_bytes_like(bv) || !value_is_object(msgv) { return value_undefined(); }
    i32 n;
    u8* p = buf_ptr(value_as_object(bv), &n);
    i32 end = to_int_arg(arg_at(args, argc, 1));
    if p == null || end < 0 || end > n { return value_undefined(); }
    for i32 i = 0; i < end; i++ {
        if *(p + i) >= cast(u8, 128) { return value_undefined(); }
    }
    // the names first, so a refusal leaves msg as it was
    i32 at = 0;
    ignore http_line(p, end, &at);
    while at < end {
        str line = http_line(p, end, &at);
        i32 colon = 0;
        while colon < line.len && *(line.data + colon) != cast(u8, 58) { colon++; }
        if colon == line.len { continue; }
        str k = http_trim(str_from(line.data, colon));
        if http_is_proto(k) { return value_undefined(); }
    }

    at = 0;
    str first = http_line(p, end, &at);
    str[3] word;
    i32 words = 0;
    i32 w0 = 0;
    for i32 i = 0; i <= first.len && words < 3; i++ {
        if i == first.len || *(first.data + i) == cast(u8, 32) {
            word[words] = str_from(first.data + w0, i - w0);
            words++;
            w0 = i + 1;
        }
    }
    str version = "1.1";
    if words == 3 && word[2].len > 0 {
        i32 slash = 0;
        while slash < word[2].len && *(word[2].data + slash) != cast(u8, 47) { slash++; }
        i32 v0 = slash + 1;
        i32 v1 = v0;
        while v1 < word[2].len && *(word[2].data + v1) != cast(u8, 47) { v1++; }
        if v0 < word[2].len && v1 > v0 { version = str_from(word[2].data + v0, v1 - v0); }
    }
    http_set(vm, msgv, "method", str_equal(word[0], "GET") ? http_str(vm, HTTP_S_GET) : new_str(vm, word[0]));
    http_set(vm, msgv, "url", words > 1 ? new_str(vm, word[1]) : value_undefined());
    http_set(vm, msgv, "httpVersion", str_equal(version, "1.1") ? http_str(vm, HTTP_S_V11) : new_str(vm, version));

    JsObject* h = js_new_object(&vm.heap, vm.object_proto);
    Value hv = value_cell(&h.head);
    vm_push(vm, hv);
    noinit u8[256] lower;
    u32 cookie = bi_atom(vm, "set-cookie");
    while at < end {
        str line = http_line(p, end, &at);
        if line.len == 0 { continue; }
        i32 colon = 0;
        while colon < line.len && *(line.data + colon) != cast(u8, 58) { colon++; }
        if colon == line.len { continue; }
        str k = http_trim(str_from(line.data, colon));
        str v = http_trim(str_from(line.data + colon + 1, line.len - colon - 1));
        u8* kb = k.len <= 256 ? &lower[0] : alloc<u8>(k.len);
        for i32 i = 0; i < k.len; i++ {
            u8 c = *(k.data + i);
            *(kb + i) = c >= cast(u8, 65) && c <= cast(u8, 90) ? cast(u8, c + 32) : c;
        }
        u32 key = vm_atom_dyn(vm, str_from(kb, k.len));
        if kb != &lower[0] { free(kb); }
        Value vs = new_str(vm, v);
        vm_push(vm, vs);
        Value* ex = props_get(&h.props, key);
        if key == cookie {
            if ex == null {
                JsObject* a = js_new_array(&vm.heap, vm.array_proto);
                js_array_set(a, 0, vs);
                props_set_desc(&h.props, key, value_cell(&a.head), PROP_DEFAULT);
            } else if value_is_array(*ex) {
                JsObject* a = value_as_object(*ex);
                js_array_set(a, a.elen, vs);
            }
        } else if ex == null {
            props_set_desc(&h.props, key, vs, PROP_DEFAULT);
        } else {
            str_buf sb;
            str_buf_init(&sb);
            str_buf_add(&sb, sview(*ex));
            str_buf_add(&sb, ", ");
            str_buf_add(&sb, v);
            Value j = new_str(vm, str_buf_to_str(&sb));
            str_buf_free(&sb);
            props_set(&h.props, key, j);
        }
        vm_pop(vm);
    }
    http_set(vm, msgv, "headers", hv);
    i32 facts = http_head_facts(vm, h, version);
    vm_pop(vm);
    return value_number(cast(f64, facts));
}

// __http_set_headers(dst, src): dst[name.toLowerCase()] = value for each
// own enumerable property of the plain object src, in for-in order, as
// writeHead's loop over setHeader does. False, with dst untouched, for a
// src that is not a plain object, a name outside ASCII or one that
// lowercases to __proto__, or a getter.
private Value nat_http_set_headers(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value dv = arg_at(args, argc, 0);
    Value sv = arg_at(args, argc, 1);
    i32 odd = OBJF_PROXY | OBJF_ARRAY | OBJF_TYPEDARRAY;
    if !value_is_object(dv) || !value_is_object(sv) { return value_bool(false); }
    JsObject* d = value_as_object(dv);
    JsObject* src = value_as_object(sv);
    if (d.obj_flags & odd) != 0 || (src.obj_flags & odd) != 0 || src.proto != vm.object_proto || src.elen != 0 {
        return value_bool(false);
    }
    PropList* props = &src.props;
    vm_props_order(vm, props);
    for i32 i = 0; i < props.len; i++ {
        Prop* pr = props.items + i;
        if !prop_enumerable(vm, pr) { continue; }
        if value_is_accessor(pr.val) { return value_bool(false); }
        str k = atom_name(&vm.atoms, pr.key);
        for i32 j = 0; j < k.len; j++ {
            if *(k.data + j) >= cast(u8, 128) { return value_bool(false); }
        }
        if http_is_proto(k) { return value_bool(false); }
    }
    noinit u8[256] lower;
    for i32 i = 0; i < props.len; i++ {
        Prop* pr = props.items + i;
        if !prop_enumerable(vm, pr) { continue; }
        str k = atom_name(&vm.atoms, pr.key);
        u8* kb = k.len <= 256 ? &lower[0] : alloc<u8>(k.len);
        bool same = true;
        for i32 j = 0; j < k.len; j++ {
            u8 c = *(k.data + j);
            if c >= cast(u8, 65) && c <= cast(u8, 90) { c = cast(u8, c + 32); same = false; }
            *(kb + j) = c;
        }
        u32 key = same ? pr.key : vm_atom_dyn(vm, str_from(kb, k.len));
        if kb != &lower[0] { free(kb); }
        props_set_desc(&d.props, key, pr.val, PROP_DEFAULT);
    }
    return value_bool(true);
}

// __http_init(obj, kind, socket, method): the fields an IncomingMessage
// (kind 0) or a ServerResponse (kind 1) starts with, in the order their
// constructors set them.
private Value nat_http_init(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value ov = arg_at(args, argc, 0);
    if !value_is_object(ov) { return value_undefined(); }
    JsObject* o = value_as_object(ov);
    Value no = value_bool(false);
    JsObject* h = js_new_object(&vm.heap, vm.object_proto);
    Value hv = value_cell(&h.head);
    vm_push(vm, hv);
    if to_int_arg(arg_at(args, argc, 1)) == 0 {
        http_set_field(vm, o, "headers", hv);
        http_set_field(vm, o, "method", value_null());
        http_set_field(vm, o, "url", value_null());
        http_set_field(vm, o, "statusCode", value_number(0.0));
        http_set_field(vm, o, "statusMessage", http_str(vm, HTTP_S_EMPTY));
        http_set_field(vm, o, "httpVersion", http_str(vm, HTTP_S_V11));
        http_set_field(vm, o, "complete", no);
        http_set_field(vm, o, "upgrade", no);
        http_set_field(vm, o, "_encoding", value_null());
    } else {
        Value method = arg_at(args, argc, 3);
        http_set_field(vm, o, "socket", arg_at(args, argc, 2));
        http_set_field(vm, o, "_method", js_truthy(method) ? method : http_str(vm, HTTP_S_GET));
        http_set_field(vm, o, "statusCode", value_number(200.0));
        http_set_field(vm, o, "statusMessage", http_str(vm, HTTP_S_EMPTY));
        http_set_field(vm, o, "headersSent", no);
        http_set_field(vm, o, "finished", no);
        http_set_field(vm, o, "writableEnded", no);
        http_set_field(vm, o, "_headers", hv);
        http_set_field(vm, o, "_keepAlive", no);
        http_set_field(vm, o, "_http10", no);
        http_set_field(vm, o, "_chunked", no);
        http_set_field(vm, o, "_onDone", value_null());
    }
    vm_pop(vm);
    return value_undefined();
}

// Appends the ASCII text of a string or number header value; false for any
// other value, or a string with a byte outside ASCII.
private bool http_add_value(VM* vm, str_buf* sb, Value v) {
    if value_is_number(v) {
        Value t = js_to_string_value(vm, v);
        str_buf_add(sb, sview(t));
        return true;
    }
    if !value_is_string(v) { return false; }
    str t = sview(v);
    for i32 i = 0; i < t.len; i++ {
        if *(t.data + i) >= cast(u8, 128) { return false; }
    }
    str_buf_add(sb, t);
    return true;
}

// A header name with the first letter of each '-' separated part in upper
// case, as the module's canon() writes it.
private void http_add_name(str_buf* sb, str k) {
    bool up = true;
    for i32 i = 0; i < k.len; i++ {
        u8 c = *(k.data + i);
        if up && c >= cast(u8, 97) && c <= cast(u8, 122) { c = cast(u8, c - 32); }
        str_buf_add_byte(sb, c);
        up = c == cast(u8, 45);
    }
}

// The response head appended to sb: the status line, a line per own
// enumerable header in for-in order (an array value gives a line per
// element), and the blank line. False for what the JavaScript formats.
private bool http_head_build(VM* vm, str_buf* sb, Value code, Value reason, Value hv) {
    if !value_is_object(hv) || (value_as_object(hv).obj_flags & (OBJF_PROXY | OBJF_ARRAY | OBJF_TYPEDARRAY)) != 0 {
        return false;
    }
    str_buf_add(sb, "HTTP/1.1 ");
    bool ok = http_add_value(vm, sb, code);
    str_buf_add_byte(sb, cast(u8, 32));
    ok = ok && http_add_value(vm, sb, reason);
    str_buf_add(sb, "\r\n");
    PropList* props = &value_as_object(hv).props;
    vm_props_order(vm, props);
    for i32 i = 0; ok && i < props.len; i++ {
        Prop* pr = props.items + i;
        if !prop_enumerable(vm, pr) { continue; }
        str k = atom_name(&vm.atoms, pr.key);
        for i32 j = 0; j < k.len; j++ {
            if *(k.data + j) >= cast(u8, 128) { ok = false; }
        }
        Value v = pr.val;
        if value_is_array(v) {
            JsObject* a = value_as_object(v);
            for i32 j = 0; ok && j < a.elen; j++ {
                http_add_name(sb, k);
                str_buf_add(sb, ": ");
                ok = http_add_value(vm, sb, js_array_get(a, j));
                str_buf_add(sb, "\r\n");
            }
        } else {
            http_add_name(sb, k);
            str_buf_add(sb, ": ");
            ok = ok && http_add_value(vm, sb, v);
            str_buf_add(sb, "\r\n");
        }
    }
    str_buf_add(sb, "\r\n");
    return ok;
}

// __http_head_bytes(code, reason, headers): the response head as a Buffer.
private Value nat_http_head_bytes(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    str_buf sb;
    str_buf_init(&sb);
    bool ok = http_head_build(vm, &sb, arg_at(args, argc, 0), arg_at(args, argc, 1), arg_at(args, argc, 2));
    Value r = ok ? buf_from_bytes(vm, sb.data, sb.len) : value_undefined();
    str_buf_free(&sb);
    return r;
}

// The http natives' constant strings, each made once and kept by the VM.
const i32 HTTP_S_EMPTY = 0;
const i32 HTTP_S_V11 = 1;
const i32 HTTP_S_GET = 2;
const i32 HTTP_S_KEEP = 3;
const i32 HTTP_S_CLOSE = 4;

private Value http_str(VM* vm, i32 which) {
    if vm.http_strs[which] == null {
        str t = "";
        if which == HTTP_S_V11 { t = "1.1"; }
        if which == HTTP_S_GET { t = "GET"; }
        if which == HTTP_S_KEEP { t = "keep-alive"; }
        if which == HTTP_S_CLOSE { t = "close"; }
        vm.http_strs[which] = gc_new_string(&vm.heap, t);
    }
    return value_cell(&vm.http_strs[which].head);
}

// A property of a response object by name, or undefined.
private Value http_field(VM* vm, JsObject* o, str name) {
    Value* v = props_get(&o.props, bi_atom(vm, name));
    return v == null ? value_undefined() : *v;
}

private void http_set_field(VM* vm, JsObject* o, str name, Value v) {
    props_set_desc(&o.props, bi_atom(vm, name), v, PROP_DEFAULT);
}

// The bytes of a string as Buffer.from(s, 'utf8') gives them, when they
// are the string's own: a lone surrogate (ED A0-BF) is spelled otherwise.
private bool http_utf8_view(Value v, u8** p, i32* n) {
    str t = sview(v);
    for i32 i = 0; i + 1 < t.len; i++ {
        if *(t.data + i) == cast(u8, 0xED) && *(t.data + i + 1) >= cast(u8, 0xA0) { return false; }
    }
    *p = t.data;
    *n = t.len;
    return true;
}

// __tls_respond(id, res, reason, body, enc): ServerResponse.end's whole
// response in one call. The framing that res._frame settles (a
// Content-Length when there is none and the status allows one, a
// Connection header, and the keep-alive a "close" in it ends), then the
// head and `body` (a Buffer, a string in UTF-8, or none for null and
// undefined), into the TLS session as one record and on to the socket;
// res.headersSent is set. The ciphertext the session still holds after
// it, -1 when the session failed, or undefined for a response left to
// the JavaScript: a chunked coding, a
// Connection or coding that is not a string, another encoding, a body
// past a record, a session with a record's worth queued, or a head the
// formatter refuses; the last two after the framing, which _frame then
// finds settled.
private Value nat_tls_respond(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 id = to_int_arg(arg_at(args, argc, 0));
    i64 fd = vm_handle_fd(vm, id);
    TlsSession* s = cast(TlsSession*, vm_handle_ext(vm, id));
    if s == null || fd < 0 || tls_pending(s) >= 16384 { return value_undefined(); }
    Value resv = arg_at(args, argc, 1);
    if !value_is_object(resv) { return value_undefined(); }
    JsObject* res = value_as_object(resv);
    Value hv = http_field(vm, res, "_headers");
    Value codev = http_field(vm, res, "statusCode");
    Value methodv = http_field(vm, res, "_method");
    if !value_is_object(hv) || !value_is_number(codev) || !value_is_string(methodv) { return value_undefined(); }
    JsObject* h = value_as_object(hv);
    if (h.obj_flags & (OBJF_PROXY | OBJF_ARRAY | OBJF_TYPEDARRAY)) != 0 { return value_undefined(); }

    // the body, as end's toBuf would make it
    Value bodyv = arg_at(args, argc, 3);
    Value encv = arg_at(args, argc, 4);
    u8* bp = null;
    i32 bn = 0;
    if value_is_string(bodyv) {
        if !value_is_undefined(encv) {
            if !value_is_string(encv) { return value_undefined(); }
            str e = sview(encv);
            if !str_equal(e, "utf8") && !str_equal(e, "utf-8") { return value_undefined(); }
        }
        if !http_utf8_view(bodyv, &bp, &bn) { return value_undefined(); }
    } else if !value_is_null(bodyv) && !value_is_undefined(bodyv) {
        if !is_bytes_like(bodyv) { return value_undefined(); }
        bp = buf_ptr(value_as_object(bodyv), &bn);
        if bp == null && bn > 0 { return value_undefined(); }
    }
    if bn > 16384 { return value_undefined(); }

    // the framing, as _frame(bn): nothing changes before every refusal
    // that could follow it has been ruled out
    Value tev = http_field(vm, h, "transfer-encoding");
    if !value_is_undefined(tev) && !value_is_null(tev) {
        if !value_is_string(tev) { return value_undefined(); }
        if http_contains_ci(sview(tev), "chunked") { return value_undefined(); }
    }
    Value connv = http_field(vm, h, "connection");
    if !value_is_undefined(connv) && !value_is_string(connv) { return value_undefined(); }
    i32 code = cast(i32, js_to_number(codev));
    bool no_length = code == 204 || code == 304 || (code >= 100 && code < 200);
    if !no_length && value_is_undefined(http_field(vm, h, "content-length")) {
        http_set_field(vm, h, "content-length", value_number(cast(f64, bn)));
    }
    bool keep = js_truthy(http_field(vm, res, "_keepAlive"));
    if value_is_undefined(connv) {
        http_set_field(vm, h, "connection", http_str(vm, keep ? HTTP_S_KEEP : HTTP_S_CLOSE));
    } else if http_contains_ci(sview(connv), "close") {
        http_set_field(vm, res, "_keepAlive", value_bool(false));
    }
    bool body_allowed = !str_equal(sview(methodv), "HEAD") && !no_length;
    if !body_allowed { bn = 0; }

    str_buf sb;
    str_buf_init(&sb);
    defer str_buf_free(&sb);
    if !http_head_build(vm, &sb, codev, arg_at(args, argc, 2), hv) {
        return value_undefined();
    }
    if sb.len + bn > 16384 { return value_undefined(); }
    if bn > 0 { str_buf_add_bytes(&sb, bp, bn); }
    http_set_field(vm, res, "headersSent", value_bool(true));
    if !tls_write(s, fd, sb.data, sb.len) { return value_int(-1); }
    // ciphertext the socket did not take waits for it to become writable
    if tls_wants_write(s) {
        vm_handle_set_interest(vm, id, cast(i16, vm_handle_interest(vm, id) | NET_POLLOUT));
    }
    return value_int(tls_pending(s));
}

private void net_install(VM* vm) {
    ignore net_init();
    vm_set_reactor_hook(vm, &net_reactor_dispatch);
    ignore def_global_fn(vm, "__tls_connect", &nat_tls_connect);
    ignore def_global_fn(vm, "__tls_server_ctx", &nat_tls_server_ctx);
    ignore def_global_fn(vm, "__tls_server_wrap", &nat_tls_server_wrap);
    ignore def_global_fn(vm, "__tls_server_ctx_free", &nat_tls_server_ctx_free);
    ignore def_global_fn(vm, "__tls_pump", &nat_tls_pump);
    ignore def_global_fn(vm, "__http_head_end", &nat_http_head_end);
    ignore def_global_fn(vm, "__http_parse_head", &nat_http_parse_head);
    ignore def_global_fn(vm, "__http_head_bytes", &nat_http_head_bytes);
    ignore def_global_fn(vm, "__http_set_headers", &nat_http_set_headers);
    ignore def_global_fn(vm, "__http_init", &nat_http_init);
    ignore def_global_fn(vm, "__tls_respond", &nat_tls_respond);
    ignore def_global_fn(vm, "__tls_read", &nat_tls_read);
    ignore def_global_fn(vm, "__tls_write", &nat_tls_write);
    ignore def_global_fn(vm, "__tls_close", &nat_tls_close);
    ignore def_global_fn(vm, "__tls_established", &nat_tls_established);
    ignore def_global_fn(vm, "__tls_verify_error", &nat_tls_verify_error);
    ignore def_global_fn(vm, "__tls_error_text", &nat_tls_error_text);
    ignore def_global_fn(vm, "__tls_error_name", &nat_tls_error_name);
    ignore def_global_fn(vm, "__tls_wants_write", &nat_tls_wants_write);
    ignore def_global_fn(vm, "__tls_pending", &nat_tls_pending);
    ignore def_global_fn(vm, "__tls_shutdown", &nat_tls_shutdown);
    ignore def_global_fn(vm, "__tls_pin_ecdsa", &nat_tls_pin_ecdsa);
    ignore def_global_fn(vm, "__tty_read", &nat_tty_read);
    ignore def_global_fn(vm, "__tty_raw", &nat_tty_raw);
    ignore def_global_fn(vm, "__tty_isatty", &nat_tty_isatty);
    ignore def_global_fn(vm, "__net_connect", &nat_net_connect);
    ignore def_global_fn(vm, "__net_listen", &nat_net_listen);
    ignore def_global_fn(vm, "__net_accept", &nat_net_accept);
    ignore def_global_fn(vm, "__net_recv", &nat_net_recv);
    ignore def_global_fn(vm, "__net_send", &nat_net_send);
    ignore def_global_fn(vm, "__net_want_write", &nat_net_want_write);
    ignore def_global_fn(vm, "__net_want_read", &nat_net_want_read);
    ignore def_global_fn(vm, "__net_send2", &nat_net_send2);
    ignore def_global_fn(vm, "__net_close", &nat_net_close);
    ignore def_global_fn(vm, "__net_shutdown", &nat_net_shutdown);
    ignore def_global_fn(vm, "__net_connect_result", &nat_net_connect_result);
    ignore def_global_fn(vm, "__net_set_owner", &nat_net_set_owner);
    ignore def_global_fn(vm, "__net_port", &nat_net_port);
    ignore def_global_fn(vm, "__net_ref", &nat_net_ref);
}

// --- Buffer: numeric accessors ----------------------------------------------
//
// One pair of helpers covers every fixed-width integer accessor: the width in
// bytes, the byte order, and whether the top bit is a sign. Reads and writes
// are range-checked, because silently reading past the end would hand back a
// plausible number built from bytes that are not there.

unsafe_union BufF32 { u32 i; f32 f; }
unsafe_union BufF64 { u64 i; f64 f; }

private bool buf_range_ok(VM* vm, JsObject* b, i32 off, i32 width) {
    if off < 0 || width < 0 || off + width > buf_len(b) {
        vm_throw_error(vm, ERR_RANGE, "Attempt to access memory outside buffer bounds");
        return false;
    }
    return true;
}

// Reads `width` bytes as an unsigned integer. Up to 6 bytes, which is what
// node allows for the variable-width accessors and enough for any of the
// fixed ones.
private i64 buf_read_uint(JsObject* b, i32 off, i32 width, bool be) {
    i64 v = 0;
    for i32 i = 0; i < width; i++ {
        i32 idx = be ? off + i : off + width - 1 - i;
        v = (v << 8) | cast(i64, buf_byte(b, idx));
    }
    return v;
}

// Sign-extends an unsigned value of `width` bytes.
private i64 buf_sign(i64 v, i32 width) {
    i64 bits = cast(i64, width) * 8;
    i64 top = cast(i64, 1) << (bits - 1);
    if (v & top) != 0 { v = v - (top << 1); }
    return v;
}

private void buf_write_uint(JsObject* b, i32 off, i32 width, bool be, i64 v) {
    for i32 i = 0; i < width; i++ {
        i32 idx = be ? off + width - 1 - i : off + i;
        buf_set_byte(b, idx, cast(i32, v & 255));
        v = v >> 8;
    }
}

// The accessor set is generated from a descriptor kept in the native's env0:
// width | (be << 8) | (signed << 16).
private Value buf_read_fixed(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    if !value_is_object(thisv) { return value_undefined(); }
    JsObject* b = value_as_object(thisv);
    i32 desc = value_as_int(value_as_native(callee).env0);
    i32 width = desc & 0xFF;
    bool be = (desc & 0x100) != 0;
    bool sgn = (desc & 0x10000) != 0;
    i32 off = to_int_arg(arg_at(args, argc, 0));
    if !buf_range_ok(vm, b, off, width) { return value_undefined(); }
    i64 v = buf_read_uint(b, off, width, be);
    if sgn { v = buf_sign(v, width); }
    return value_number(cast(f64, v));
}

private Value buf_write_fixed(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    if !value_is_object(thisv) { return value_undefined(); }
    JsObject* b = value_as_object(thisv);
    i32 desc = value_as_int(value_as_native(callee).env0);
    i32 width = desc & 0xFF;
    bool be = (desc & 0x100) != 0;
    i32 off = to_int_arg(arg_at(args, argc, 1));
    if !buf_range_ok(vm, b, off, width) { return value_undefined(); }
    f64 raw = js_to_number(arg_at(args, argc, 0));
    buf_write_uint(b, off, width, be, cast(i64, raw));
    return value_number(cast(f64, off + width));
}

// The variable-width accessors take the width as an argument instead.
private Value buf_read_var(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    if !value_is_object(thisv) { return value_undefined(); }
    JsObject* b = value_as_object(thisv);
    i32 desc = value_as_int(value_as_native(callee).env0);
    bool be = (desc & 0x100) != 0;
    bool sgn = (desc & 0x10000) != 0;
    i32 off = to_int_arg(arg_at(args, argc, 0));
    i32 width = to_int_arg(arg_at(args, argc, 1));
    if width < 1 || width > 6 {
        vm_throw_error(vm, ERR_RANGE, "byteLength must be >= 1 and <= 6");
        return value_undefined();
    }
    if !buf_range_ok(vm, b, off, width) { return value_undefined(); }
    i64 v = buf_read_uint(b, off, width, be);
    if sgn { v = buf_sign(v, width); }
    return value_number(cast(f64, v));
}

private Value buf_write_var(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    if !value_is_object(thisv) { return value_undefined(); }
    JsObject* b = value_as_object(thisv);
    i32 desc = value_as_int(value_as_native(callee).env0);
    bool be = (desc & 0x100) != 0;
    i32 off = to_int_arg(arg_at(args, argc, 1));
    i32 width = to_int_arg(arg_at(args, argc, 2));
    if width < 1 || width > 6 {
        vm_throw_error(vm, ERR_RANGE, "byteLength must be >= 1 and <= 6");
        return value_undefined();
    }
    if !buf_range_ok(vm, b, off, width) { return value_undefined(); }
    buf_write_uint(b, off, width, be, cast(i64, js_to_number(arg_at(args, argc, 0))));
    return value_number(cast(f64, off + width));
}

private Value buf_read_float(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    if !value_is_object(thisv) { return value_undefined(); }
    JsObject* b = value_as_object(thisv);
    i32 desc = value_as_int(value_as_native(callee).env0);
    i32 width = desc & 0xFF;
    bool be = (desc & 0x100) != 0;
    i32 off = to_int_arg(arg_at(args, argc, 0));
    if !buf_range_ok(vm, b, off, width) { return value_undefined(); }
    i64 bits = buf_read_uint(b, off, width, be);
    if width == 4 {
        BufF32 u;
        u.i = cast(u32, bits);
        return value_number(cast(f64, u.f));
    }
    BufF64 u;
    u.i = cast(u64, bits);
    return value_number(u.f);
}

private Value buf_write_float(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    if !value_is_object(thisv) { return value_undefined(); }
    JsObject* b = value_as_object(thisv);
    i32 desc = value_as_int(value_as_native(callee).env0);
    i32 width = desc & 0xFF;
    bool be = (desc & 0x100) != 0;
    i32 off = to_int_arg(arg_at(args, argc, 1));
    if !buf_range_ok(vm, b, off, width) { return value_undefined(); }
    f64 x = js_to_number(arg_at(args, argc, 0));
    i64 bits = 0;
    if width == 4 {
        BufF32 u;
        u.f = cast(f32, x);
        bits = cast(i64, cast(u64, u.i));
    } else {
        BufF64 u;
        u.f = x;
        bits = cast(i64, u.i);
    }
    buf_write_uint(b, off, width, be, bits);
    return value_number(cast(f64, off + width));
}

// A BigInt for an unsigned 64-bit pattern, built in two halves since the
// integer constructor takes a signed value.
private BigNum bn_from_u64x(u64 v) {
    BigNum hi = bn_from_i64(cast(i64, v >> 32));
    BigNum sh = bn_shl(hi, 32);
    BigNum lo = bn_from_i64(cast(i64, v & 0xFFFFFFFF));
    BigNum r = bn_add(sh, lo);
    bn_free(&hi);
    bn_free(&sh);
    bn_free(&lo);
    return r;
}

// The low 64 bits of a BigInt, as two's complement for a negative one.
private u64 bn_low_u64(BigNum a) {
    BigNum one = bn_from_i64(1);
    BigNum big = bn_shl(one, 64);
    BigNum mask = bn_sub(big, one);
    BigNum m = bn_and(a, mask);
    // m is non-negative and below 2^64, so folding its limbs from the top
    // stays in range
    u64 v = 0;
    for i32 i = m.n - 1; i >= 0; i-- { v = v * cast(u64, 1000000000) + cast(u64, *(m.limbs + i)); }
    bn_free(&one);
    bn_free(&big);
    bn_free(&mask);
    bn_free(&m);
    return v;
}

private Value buf_read_big(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    if !value_is_object(thisv) { return value_undefined(); }
    JsObject* b = value_as_object(thisv);
    i32 desc = value_as_int(value_as_native(callee).env0);
    bool be = (desc & 0x100) != 0;
    bool sgn = (desc & 0x10000) != 0;
    i32 off = to_int_arg(arg_at(args, argc, 0));
    if !buf_range_ok(vm, b, off, 8) { return value_undefined(); }
    u64 v = 0;
    for i32 i = 0; i < 8; i++ {
        i32 idx = be ? off + i : off + 7 - i;
        v = (v << 8) | cast(u64, buf_byte(b, idx));
    }
    BigNum r = bn_from_u64x(v);
    if sgn && (v >> 63) != 0 {
        BigNum one = bn_from_i64(1);
        BigNum big = bn_shl(one, 64);
        BigNum wrapped = bn_sub(r, big);
        bn_free(&r);
        bn_free(&one);
        bn_free(&big);
        r = wrapped;
    }
    GcBigInt* g = js_new_bigint(&vm.heap, r);
    bn_free(&r);
    return value_cell(&g.head);
}

private Value buf_write_big(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    if !value_is_object(thisv) { return value_undefined(); }
    JsObject* b = value_as_object(thisv);
    i32 desc = value_as_int(value_as_native(callee).env0);
    bool be = (desc & 0x100) != 0;
    Value val = arg_at(args, argc, 0);
    if !value_is_bigint(val) {
        vm_throw_error(vm, ERR_TYPE, "The \"value\" argument must be of type bigint");
        return value_undefined();
    }
    i32 off = to_int_arg(arg_at(args, argc, 1));
    if !buf_range_ok(vm, b, off, 8) { return value_undefined(); }
    u64 v = bn_low_u64(bigint_view(value_as_bigint(val)));
    for i32 i = 0; i < 8; i++ {
        i32 idx = be ? off + 7 - i : off + i;
        buf_set_byte(b, idx, cast(i32, v & 255));
        v = v >> 8;
    }
    return value_number(cast(f64, off + 8));
}

// Reverses each group of `n` bytes in place, for callers moving between byte
// orders. The length must be a whole number of groups.
private Value buf_swap(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    if !value_is_object(thisv) { return value_undefined(); }
    JsObject* b = value_as_object(thisv);
    i32 n = value_as_int(value_as_native(callee).env0);
    i32 len = buf_len(b);
    if (len % n) != 0 {
        vm_throw_error(vm, ERR_RANGE, "Buffer size must be a multiple of the element size");
        return value_undefined();
    }
    i32 g = 0;
    while g < len {
        for i32 i = 0; i < n / 2; i++ {
            i32 lo = buf_byte(b, g + i);
            i32 hi = buf_byte(b, g + n - 1 - i);
            buf_set_byte(b, g + i, hi);
            buf_set_byte(b, g + n - 1 - i, lo);
        }
        g += n;
    }
    return thisv;
}

// Installs one numeric accessor. The descriptor rides in env0 so a single
// implementation covers every width, byte order and signedness.
private void def_buf_num(VM* vm, str name, NativeFn f, i32 width, bool be, bool sgn) {
    JsNative* n = js_new_native(&vm.heap, f, name);
    n.env0 = value_int(width | (be ? 0x100 : 0) | (sgn ? 0x10000 : 0));
    props_set_desc(&vm.buffer_proto.props, bi_atom(vm, name), value_cell(&n.head), METHOD_ATTRS);
}

private void def_buf_swap(VM* vm, str name, i32 group) {
    JsNative* n = js_new_native(&vm.heap, &buf_swap, name);
    n.env0 = value_int(group);
    props_set_desc(&vm.buffer_proto.props, bi_atom(vm, name), value_cell(&n.head), METHOD_ATTRS);
}

// __buf_mask(source, mask, output, offset, length): the WebSocket masking
// step, output[offset + i] = source[i] ^ mask[i & 3]. Behind the bufferutil
// module; in JS this is a loop over every byte of every frame.
private Value nat_buf_mask(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value sv = arg_at(args, argc, 0);
    Value mv = arg_at(args, argc, 1);
    Value ov = arg_at(args, argc, 2);
    if !is_bytes_like(sv) || !is_bytes_like(mv) || !is_bytes_like(ov) {
        vm_throw_error(vm, ERR_TYPE, "mask expects byte arrays");
        return value_undefined();
    }
    JsObject* so = value_as_object(sv);
    JsObject* mo = value_as_object(mv);
    JsObject* oo = value_as_object(ov);
    i32 off = to_int_arg(arg_at(args, argc, 3));
    i32 len = to_int_arg(arg_at(args, argc, 4));
    i32 sn;
    i32 mn;
    i32 on;
    u8* sp = buf_ptr(so, &sn);
    u8* mp = buf_ptr(mo, &mn);
    u8* op = buf_ptr(oo, &on);
    if mn < 4 || off < 0 || len < 0 || len > sn || off + len > on {
        vm_throw_error(vm, ERR_RANGE, "mask: offset or length out of bounds");
        return value_undefined();
    }
    if sp != null && mp != null && op != null {
        for i32 i = 0; i < len; i++ { *(op + off + i) = cast(u8, *(sp + i) ^ *(mp + (i & 3))); }
        return value_undefined();
    }
    for i32 i = 0; i < len; i++ { buf_set_byte(oo, off + i, buf_byte(so, i) ^ buf_byte(mo, i & 3)); }
    return value_undefined();
}

// __buf_mask_frame(payload, out, hdr, length): the client side of masking
// in one step. Four key bytes go to out[hdr..hdr+4) and the payload, masked
// with them, to out[hdr+4..). The keys come from a pool of random bytes
// filled in bulk, one call to the system's generator per thousand frames.
private threadlocal u8[4096] g_mask_pool;
private threadlocal i32 g_mask_at = 4096;

private Value nat_buf_mask_frame(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value sv = arg_at(args, argc, 0);
    Value ov = arg_at(args, argc, 1);
    if !is_bytes_like(sv) || !is_bytes_like(ov) {
        vm_throw_error(vm, ERR_TYPE, "mask expects byte arrays");
        return value_undefined();
    }
    JsObject* so = value_as_object(sv);
    JsObject* oo = value_as_object(ov);
    i32 hdr = to_int_arg(arg_at(args, argc, 2));
    i32 len = to_int_arg(arg_at(args, argc, 3));
    i32 sn;
    i32 on;
    u8* sp = buf_ptr(so, &sn);
    u8* op = buf_ptr(oo, &on);
    if sp == null || op == null || hdr < 0 || len < 0 || len > sn || hdr + 4 + len > on {
        vm_throw_error(vm, ERR_RANGE, "mask: offset or length out of bounds");
        return value_undefined();
    }
    if g_mask_at + 4 > 4096 {
        if !os_random(&g_mask_pool[0], 4096) {
            vm_throw_error(vm, ERR_ERROR, "no entropy for a mask key");
            return value_undefined();
        }
        g_mask_at = 0;
    }
    u8* key = &g_mask_pool[g_mask_at];
    g_mask_at += 4;
    u8* dst = op + hdr;
    *dst = *key;
    *(dst + 1) = *(key + 1);
    *(dst + 2) = *(key + 2);
    *(dst + 3) = *(key + 3);
    dst += 4;
    for i32 i = 0; i < len; i++ { *(dst + i) = cast(u8, *(sp + i) ^ *(key + (i & 3))); }
    return value_undefined();
}

// __ws_head(chunk, off, fragOp): decodes the header of a frame from a
// server (unmasked) at chunk[off..], and checks it the way the receiving
// side must. Returns len * 256 + hcode * 32 + fin * 16 + op when the header
// is whole and valid, where hcode 0/1/2 stands for a 2/4/10-byte header; -n
// when n bytes of header are needed but not there; and
// a code at or below -100 for a frame that fails the connection:
//   -100 reserved bits set, -101 masked, -102 an invalid control frame or
//   unknown opcode, -103 too large, -104 a continuation with no message
//   open, -105 a new message inside a fragmented one.
private Value nat_ws_head(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value cv = arg_at(args, argc, 0);
    if !is_bytes_like(cv) {
        vm_throw_error(vm, ERR_TYPE, "expected a byte array");
        return value_undefined();
    }
    i32 off = to_int_arg(arg_at(args, argc, 1));
    i32 frag = to_int_arg(arg_at(args, argc, 2));
    i32 n;
    u8* p = buf_ptr(value_as_object(cv), &n);
    if p == null || off < 0 { return value_int(-2); }
    i32 have = n - off;
    if have < 2 { return value_int(-2); }
    i32 b0 = cast(i32, *(p + off));
    i32 b1 = cast(i32, *(p + off + 1));
    i32 op = b0 & 0x0f;
    bool fin = (b0 & 0x80) != 0;
    i64 len = cast(i64, b1 & 0x7f);
    i32 hdr = 2;
    if len == 126 { hdr = 4; }
    else if len == 127 { hdr = 10; }
    if (b1 & 0x80) != 0 { hdr += 4; }
    if have < hdr { return value_int(0 - hdr); }
    if len == 126 {
        len = (cast(i64, *(p + off + 2)) << 8) | cast(i64, *(p + off + 3));
    } else if len == 127 {
        if *(p + off + 2) != 0 || *(p + off + 3) != 0 || *(p + off + 4) != 0 || *(p + off + 5) != 0
            || (*(p + off + 6) & 0x80) != 0 { return value_int(-103); }
        len = (cast(i64, *(p + off + 6)) << 24) | (cast(i64, *(p + off + 7)) << 16)
            | (cast(i64, *(p + off + 8)) << 8) | cast(i64, *(p + off + 9));
    }
    if (b0 & 0x70) != 0 { return value_int(-100); }
    if (b1 & 0x80) != 0 { return value_int(-101); }
    if op >= 8 {
        if !fin || len > 125 || (op != 8 && op != 9 && op != 10) { return value_int(-102); }
    } else if op == 0 {
        if frag == -1 { return value_int(-104); }
    } else if op == 1 || op == 2 {
        if frag != -1 { return value_int(-105); }
    } else {
        return value_int(-102);
    }
    i64 hcode = hdr == 2 ? 0 : (hdr == 4 ? 1 : 2);
    i64 code = len * 256 + hcode * 32 + (fin ? 16 : 0) + cast(i64, op);
    return value_number(cast(f64, code));
}

// __buf_unmask(buffer, mask): the same, in place.
private Value nat_buf_unmask(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value bv = arg_at(args, argc, 0);
    Value mv = arg_at(args, argc, 1);
    if !is_bytes_like(bv) || !is_bytes_like(mv) {
        vm_throw_error(vm, ERR_TYPE, "unmask expects byte arrays");
        return value_undefined();
    }
    JsObject* bo = value_as_object(bv);
    JsObject* mo = value_as_object(mv);
    i32 bn;
    i32 mn;
    u8* bp = buf_ptr(bo, &bn);
    u8* mp = buf_ptr(mo, &mn);
    if mn < 4 {
        vm_throw_error(vm, ERR_RANGE, "unmask: the mask is 4 bytes");
        return value_undefined();
    }
    if bp != null && mp != null {
        for i32 i = 0; i < bn; i++ { *(bp + i) = cast(u8, *(bp + i) ^ *(mp + (i & 3))); }
        return value_undefined();
    }
    for i32 i = 0; i < bn; i++ { buf_set_byte(bo, i, buf_byte(bo, i) ^ buf_byte(mo, i & 3)); }
    return value_undefined();
}

// __utf8_valid(bytes[, start[, end]]): well-formed UTF-8, by the decoder's
// rules, over the whole array or a range of it.
private Value nat_utf8_valid(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value bv = arg_at(args, argc, 0);
    if !is_bytes_like(bv) {
        vm_throw_error(vm, ERR_TYPE, "isValidUTF8 expects a byte array");
        return value_undefined();
    }
    JsObject* bo = value_as_object(bv);
    i32 n;
    u8* p = buf_ptr(bo, &n);
    i32 start = argc > 1 && !value_is_undefined(arg_at(args, argc, 1)) ? to_int_arg(arg_at(args, argc, 1)) : 0;
    i32 end = argc > 2 && !value_is_undefined(arg_at(args, argc, 2)) ? to_int_arg(arg_at(args, argc, 2)) : n;
    if start < 0 { start = 0; }
    if end > n { end = n; }
    if end < start { end = start; }
    if p != null { return value_bool(utf8_is_valid(p + start, end - start)); }
    i32 m = end - start;
    u8* tmp = alloc<u8>(m > 0 ? m : 1);
    for i32 i = 0; i < m; i++ { *(tmp + i) = cast(u8, buf_byte(bo, start + i)); }
    bool ok = utf8_is_valid(tmp, m);
    free(tmp);
    return value_bool(ok);
}

private Value nat_buffer_compare_static(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value a = arg_at(args, argc, 0);
    Value b = arg_at(args, argc, 1);
    if !is_buffer(vm, a) || !is_buffer(vm, b) {
        vm_throw_error(vm, ERR_TYPE, "Buffer.compare expects two buffers");
        return value_undefined();
    }
    return nat_buf_compare(vmp, callee, a, &b, 1);
}

private Value nat_buffer_is_encoding(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    Value v = arg_at(args, argc, 0);
    if !value_is_string(v) { return value_bool(false); }
    return value_bool(buf_enc_id(sview(v)) >= 0);
}

private void buffer_install(VM* vm) {
    vm.buffer_proto = js_new_object(&vm.heap, vm.ta_protos[TA_KIND_U8]);
    JsNative* ctor = def_global_fn(vm, "Buffer", &nat_buffer_ctor);
    props_set_desc(&ctor.props, vm.atom_prototype, value_cell(&vm.buffer_proto.head), 0);
    link_ctor(vm, vm.buffer_proto, ctor);

    def_static(vm, ctor, "from", &nat_buffer_from);
    def_static(vm, ctor, "alloc", &nat_buffer_alloc);
    def_static(vm, ctor, "allocUnsafe", &nat_buffer_alloc);
    def_static(vm, ctor, "allocUnsafeSlow", &nat_buffer_alloc);
    def_static(vm, ctor, "concat", &nat_buffer_concat);
    def_static(vm, ctor, "isBuffer", &nat_buffer_is_buffer);
    def_static(vm, ctor, "byteLength", &nat_buffer_byte_length);

    def_method(vm, vm.buffer_proto, "toString", &nat_buf_to_string);
    def_method(vm, vm.buffer_proto, "slice", &nat_buf_slice);
    def_method(vm, vm.buffer_proto, "subarray", &nat_buf_slice);
    def_method(vm, vm.buffer_proto, "equals", &nat_buf_equals);
    def_method(vm, vm.buffer_proto, "compare", &nat_buf_compare);
    def_method(vm, vm.buffer_proto, "copy", &nat_buf_copy);
    def_method(vm, vm.buffer_proto, "fill", &nat_buf_fill);
    def_method(vm, vm.buffer_proto, "write", &nat_buf_write);
    def_method(vm, vm.buffer_proto, "indexOf", &nat_buf_index_of);
    def_method(vm, vm.buffer_proto, "lastIndexOf", &nat_buf_last_index_of);
    def_method(vm, vm.buffer_proto, "includes", &nat_buf_includes);
    def_method(vm, vm.buffer_proto, "toJSON", &nat_buf_to_json);

    // The signed and floating-point accessors, plus the variable-width pair,
    // all share one implementation; the descriptor in env0 says which.
    def_buf_num(vm, "readInt8", &buf_read_fixed, 1, false, true);
    def_buf_num(vm, "writeInt8", &buf_write_fixed, 1, false, true);
    def_buf_num(vm, "readInt16LE", &buf_read_fixed, 2, false, true);
    def_buf_num(vm, "readInt16BE", &buf_read_fixed, 2, true, true);
    def_buf_num(vm, "writeInt16LE", &buf_write_fixed, 2, false, true);
    def_buf_num(vm, "writeInt16BE", &buf_write_fixed, 2, true, true);
    def_buf_num(vm, "readInt32LE", &buf_read_fixed, 4, false, true);
    def_buf_num(vm, "readInt32BE", &buf_read_fixed, 4, true, true);
    def_buf_num(vm, "writeInt32LE", &buf_write_fixed, 4, false, true);
    def_buf_num(vm, "writeInt32BE", &buf_write_fixed, 4, true, true);
    def_buf_num(vm, "readFloatLE", &buf_read_float, 4, false, false);
    def_buf_num(vm, "readFloatBE", &buf_read_float, 4, true, false);
    def_buf_num(vm, "writeFloatLE", &buf_write_float, 4, false, false);
    def_buf_num(vm, "writeFloatBE", &buf_write_float, 4, true, false);
    def_buf_num(vm, "readDoubleLE", &buf_read_float, 8, false, false);
    def_buf_num(vm, "readDoubleBE", &buf_read_float, 8, true, false);
    def_buf_num(vm, "writeDoubleLE", &buf_write_float, 8, false, false);
    def_buf_num(vm, "writeDoubleBE", &buf_write_float, 8, true, false);
    def_buf_num(vm, "readUIntLE", &buf_read_var, 0, false, false);
    def_buf_num(vm, "readUIntBE", &buf_read_var, 0, true, false);
    def_buf_num(vm, "readIntLE", &buf_read_var, 0, false, true);
    def_buf_num(vm, "readIntBE", &buf_read_var, 0, true, true);
    def_buf_num(vm, "writeUIntLE", &buf_write_var, 0, false, false);
    def_buf_num(vm, "writeUIntBE", &buf_write_var, 0, true, false);
    def_buf_num(vm, "writeIntLE", &buf_write_var, 0, false, true);
    def_buf_num(vm, "writeIntBE", &buf_write_var, 0, true, true);
    def_buf_num(vm, "readUInt8", &buf_read_fixed, 1, false, false);
    def_buf_num(vm, "writeUInt8", &buf_write_fixed, 1, false, false);
    def_buf_num(vm, "readUInt16LE", &buf_read_fixed, 2, false, false);
    def_buf_num(vm, "readUInt16BE", &buf_read_fixed, 2, true, false);
    def_buf_num(vm, "writeUInt16LE", &buf_write_fixed, 2, false, false);
    def_buf_num(vm, "writeUInt16BE", &buf_write_fixed, 2, true, false);
    def_buf_num(vm, "readUInt32LE", &buf_read_fixed, 4, false, false);
    def_buf_num(vm, "readUInt32BE", &buf_read_fixed, 4, true, false);
    def_buf_num(vm, "writeUInt32LE", &buf_write_fixed, 4, false, false);
    def_buf_num(vm, "writeUInt32BE", &buf_write_fixed, 4, true, false);

    def_buf_num(vm, "readBigUInt64LE", &buf_read_big, 8, false, false);
    def_buf_num(vm, "readBigUInt64BE", &buf_read_big, 8, true, false);
    def_buf_num(vm, "readBigInt64LE", &buf_read_big, 8, false, true);
    def_buf_num(vm, "readBigInt64BE", &buf_read_big, 8, true, true);
    def_buf_num(vm, "writeBigUInt64LE", &buf_write_big, 8, false, false);
    def_buf_num(vm, "writeBigUInt64BE", &buf_write_big, 8, true, false);
    def_buf_num(vm, "writeBigInt64LE", &buf_write_big, 8, false, true);
    def_buf_num(vm, "writeBigInt64BE", &buf_write_big, 8, true, true);

    def_buf_swap(vm, "swap16", 2);
    def_buf_swap(vm, "swap32", 4);
    def_buf_swap(vm, "swap64", 8);
    def_static(vm, ctor, "compare", &nat_buffer_compare_static);
    def_static(vm, ctor, "isEncoding", &nat_buffer_is_encoding);
    // the frame helpers behind the bufferutil and utf-8-validate modules
    ignore def_global_fn(vm, "__buf_mask", &nat_buf_mask);
    ignore def_global_fn(vm, "__buf_unmask", &nat_buf_unmask);
    ignore def_global_fn(vm, "__buf_mask_frame", &nat_buf_mask_frame);
    ignore def_global_fn(vm, "__ws_head", &nat_ws_head);
    ignore def_global_fn(vm, "__utf8_valid", &nat_utf8_valid);
    props_set_desc(&ctor.props, bi_atom(vm, "poolSize"), value_number(8192.0), PROP_DEFAULT);
}

// --- TextEncoder / TextDecoder ----------------------------------------------
//
// The WHATWG encoding APIs over UTF-8, plus latin1 decode.

// Bytes of a Buffer, typed array or ArrayBuffer. False for anything else.
private bool codec_bytes(VM* vm, Value v, str_buf* out) {
    if !value_is_object(v) { return false; }
    JsObject* o = value_as_object(v);
    if is_arraybuffer(vm, v) {
        GcBytes* gb = value_as_bytes(*(o.elems));
        str_buf_add_bytes(out, gb_data(gb), gb.len);
        return true;
    }
    if (o.obj_flags & OBJF_TYPEDARRAY) != 0 {
        JsObject* ab = ta_buffer(vm, o);
        if ab == null { return false; }
        GcBytes* gb = value_as_bytes(*(ab.elems));
        i32 off = ta_off(vm, o);
        i32 n = ta_len(vm, o) * ta_elem_size(ta_kind(vm, o));
        if off < 0 || n < 0 || off + n > gb.len { return false; }
        str_buf_add_bytes(out, gb_data(gb) + off, n);
        return true;
    }
    if value_is_array(v) {
        for i32 i = 0; i < o.elen; i++ { str_buf_add_byte(out, cast(u8, buf_byte(o, i))); }
        return true;
    }
    return false;
}

private Value nat_textencoder_ctor(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* inst = js_new_object(&vm.heap, vm.textenc_proto);
    return value_cell(&inst.head);
}

// A lone surrogate has no UTF-8 form, so it encodes as U+FFFD.
private Value nat_textencoder_encode(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value a = arg_at(args, argc, 0);
    Value s = value_is_undefined(a) ? new_str(vm, "") : js_to_string_value(vm, a);
    vm_push(vm, s);
    str_buf sb;
    str_buf_init(&sb);
    wtf8_sanitize_into(&sb, sview(s));
    Value r = ta_alloc(vm, TA_KIND_U8, sb.len);
    i32 n;
    u8* p = ta_bytes(value_as_object(r), &n);
    if p != null && n > 0 { memcpy(p, sb.data, cast(i64, n)); }
    str_buf_free(&sb);
    vm_pop(vm);
    return r;
}

// Fills dst with as many whole code points as fit. `read` counts UTF-16
// units taken from the source, `written` the bytes stored.
private Value nat_textencoder_encodeinto(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value a = arg_at(args, argc, 0);
    Value dv = arg_at(args, argc, 1);
    if !vm_is_typed_array(dv) {
        vm_throw_error(vm, ERR_TYPE, "encodeInto expects a Uint8Array destination");
        return value_undefined();
    }
    JsObject* dst = value_as_object(dv);
    Value s = value_is_undefined(a) ? new_str(vm, "") : js_to_string_value(vm, a);
    vm_push(vm, s);
    str_buf sb;
    str_buf_init(&sb);
    wtf8_sanitize_into(&sb, sview(s));
    i32 cap = ta_len(vm, dst) * ta_elem_size(ta_kind(vm, dst));
    i32 read = 0;
    i32 written = 0;
    i32 i = 0;
    while i < sb.len {
        i32 c = cast(i32, *(sb.data + i));
        i32 seq = 1;
        if (c & 0xE0) == 0xC0 { seq = 2; }
        else if (c & 0xF0) == 0xE0 { seq = 3; }
        else if (c & 0xF8) == 0xF0 { seq = 4; }
        if written + seq > cap { break; }
        for i32 k = 0; k < seq; k++ {
            vm_ta_set(vm, dst, written + k, value_int(cast(i32, *(sb.data + i + k))));
        }
        written = written + seq;
        read = read + (seq == 4 ? 2 : 1);
        i = i + seq;
    }
    str_buf_free(&sb);
    JsObject* res = js_new_object(&vm.heap, vm.object_proto);
    vm_push(vm, value_cell(&res.head));
    def_value(vm, res, "read", value_int(read));
    def_value(vm, res, "written", value_int(written));
    vm.sp -= 2;
    return value_cell(&res.head);
}

// The label set tsmc decodes. An unknown one is a RangeError, so a caller
// hears about it instead of silently getting UTF-8.
private str codec_label(str l) {
    if ci_eq(l, "utf-8") || ci_eq(l, "utf8") || ci_eq(l, "unicode-1-1-utf-8") { return "utf-8"; }
    if ci_eq(l, "latin1") || ci_eq(l, "iso-8859-1") || ci_eq(l, "windows-1252")
        || ci_eq(l, "binary") || ci_eq(l, "l1") || ci_eq(l, "iso8859-1") {
        return "windows-1252";
    }
    str none;
    none.data = null;
    none.len = 0;
    return none;
}

private Value nat_textdecoder_ctor(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    str canon = "utf-8";
    Value label = arg_at(args, argc, 0);
    if !value_is_undefined(label) {
        Value ls = js_to_string_value(vm, label);
        vm_push(vm, ls);
        canon = codec_label(sview(ls));
        vm_pop(vm);
        if canon.data == null {
            vm_throw_error(vm, ERR_RANGE, "unsupported encoding label");
            return value_undefined();
        }
    }
    bool fatal = false;
    bool ignore_bom = false;
    Value opts = arg_at(args, argc, 1);
    if value_is_object(opts) {
        Value f;
        if vm_get_prop_value(vm, opts, bi_atom(vm, "fatal"), &f) { fatal = js_truthy(f); }
        Value b;
        if vm_get_prop_value(vm, opts, bi_atom(vm, "ignoreBOM"), &b) { ignore_bom = js_truthy(b); }
    }
    JsObject* inst = js_new_object(&vm.heap, vm.textdec_proto);
    vm_push(vm, value_cell(&inst.head));
    def_value(vm, inst, "encoding", new_str(vm, canon));
    def_value(vm, inst, "fatal", value_bool(fatal));
    def_value(vm, inst, "ignoreBOM", value_bool(ignore_bom));
    vm_pop(vm);
    return value_cell(&inst.head);
}

private bool decoder_flag(VM* vm, Value thisv, str name) {
    Value v;
    if !vm_get_prop_value(vm, thisv, bi_atom(vm, name), &v) { return false; }
    return js_truthy(v);
}

private Value nat_textdecoder_decode(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value inp = arg_at(args, argc, 0);
    if value_is_undefined(inp) { return new_str(vm, ""); }
    str_buf sb;
    str_buf_init(&sb);
    if !codec_bytes(vm, inp, &sb) {
        str_buf_free(&sb);
        vm_throw_error(vm, ERR_TYPE, "decode expects a buffer, typed array or ArrayBuffer");
        return value_undefined();
    }
    i32 enc = ENC_UTF8;
    Value encv;
    if vm_get_prop_value(vm, thisv, bi_atom(vm, "encoding"), &encv) && value_is_string(encv) {
        if !ci_eq(sview(encv), "utf-8") { enc = ENC_LATIN1; }
    }
    i32 start = 0;
    if enc == ENC_UTF8 {
        if decoder_flag(vm, thisv, "fatal") && !utf8_is_valid(sb.data, sb.len) {
            str_buf_free(&sb);
            vm_throw_error(vm, ERR_TYPE, "invalid byte sequence");
            return value_undefined();
        }
        // The BOM is a marker, not text, unless the caller asked to keep it.
        if !decoder_flag(vm, thisv, "ignoreBOM") && sb.len >= 3
            && *(sb.data) == 0xEF && *(sb.data + 1) == 0xBB && *(sb.data + 2) == 0xBF {
            start = 3;
        }
    }
    Value tmp = buf_from_bytes(vm, sb.data, sb.len);
    str_buf_free(&sb);
    vm_push(vm, tmp);
    JsObject* b = value_as_object(tmp);
    Value r = bytes_to_str(vm, b, enc, start, buf_len(b));
    vm_pop(vm);
    return r;
}

private void textcodec_install(VM* vm) {
    vm.textenc_proto = js_new_object(&vm.heap, vm.object_proto);
    JsNative* ec = def_global_fn(vm, "TextEncoder", &nat_textencoder_ctor);
    props_set_desc(&ec.props, vm.atom_prototype, value_cell(&vm.textenc_proto.head), 0);
    link_ctor(vm, vm.textenc_proto, ec);
    def_method(vm, vm.textenc_proto, "encode", &nat_textencoder_encode);
    def_method(vm, vm.textenc_proto, "encodeInto", &nat_textencoder_encodeinto);
    def_value(vm, vm.textenc_proto, "encoding", new_str(vm, "utf-8"));
    def_tag(vm, vm.textenc_proto, "TextEncoder");

    vm.textdec_proto = js_new_object(&vm.heap, vm.object_proto);
    JsNative* dc = def_global_fn(vm, "TextDecoder", &nat_textdecoder_ctor);
    props_set_desc(&dc.props, vm.atom_prototype, value_cell(&vm.textdec_proto.head), 0);
    link_ctor(vm, vm.textdec_proto, dc);
    def_method(vm, vm.textdec_proto, "decode", &nat_textdecoder_decode);
    def_tag(vm, vm.textdec_proto, "TextDecoder");
}

// --- node built-in modules: path / fs ---------------------------------------
//
// Reached via `import path from 'path'` / `import fs from 'fs'` (and the
// `node:` prefix). The loader binds a synthetic module whose namespace
// carries `default` (the module object) plus every function as a named
// export, so all three import forms work.

when os(windows) {
    private bool path_is_sep(u8 c) { return c == '/' || c == '\\'; }
    private str path_sep_str() { return "\\"; }
    private u8 path_sep_ch() { return cast(u8, 92); }   // backslash
    private str path_delim_str() { return ";"; }
}
else when os(macos) || os(ios) || os(linux) || os(android) || os(wasm) {
    private bool path_is_sep(u8 c) { return c == '/'; }
    private str path_sep_str() { return "/"; }
    private u8 path_sep_ch() { return cast(u8, '/'); }
    private str path_delim_str() { return ":"; }
}
else when os(uefi) {
    // The file namespace is flat and posix-shaped: one root, forward
    // slashes, no drive letters.
    private bool path_is_sep(u8 c) { return c == '/'; }
    private str path_sep_str() { return "/"; }
    private u8 path_sep_ch() { return cast(u8, '/'); }
    private str path_delim_str() { return ":"; }
}
else {
    // No arm for this target. Add a `when os(...)` arm above rather
    // than assuming another platform's path conventions.
    tsmc_unsupported_target__add_a_when_os_arm _unsupported_path;
}

// Coerces arg[i] to a string and keeps it rooted for the caller (which
// must vm_pop once done reading the returned view).
private str path_arg(VM* vm, Value* args, i32 argc, i32 i) {
    Value sv = js_to_string_value(vm, arg_at(args, argc, i));
    vm_push(vm, sv);
    return sview(sv);
}

// --- path flavours ----------------------------------------------------------
//
// `path` follows the host, and path.posix / path.win32 expose the other
// flavour so a program can manipulate foreign paths deliberately. The two
// differ only in what separates segments and what can start a root, so one
// implementation serves all three: every path native carries its flavour in
// env0 and reads it back through pf_of.

when os(windows) {
    private bool pf_host() { return true; }
}
else when os(macos) || os(ios) || os(linux) || os(android) || os(wasm) {
    private bool pf_host() { return false; }
}
else when os(uefi) {
    private bool pf_host() { return false; }
}
else {
    // No arm for this target. Add a `when os(...)` arm above rather
    // than assuming another platform's path conventions.
    tsmc_unsupported_target__add_a_when_os_arm _unsupported_pathflavour;
}

private bool pf_is_sep(bool win, u8 c) {
    if c == '/' { return true; }
    return win && c == cast(u8, 92);
}
private u8 pf_sep_ch(bool win) { return win ? cast(u8, 92) : cast(u8, '/'); }
private str pf_sep_str(bool win) { return win ? "\\" : "/"; }
private str pf_delim_str(bool win) { return win ? ";" : ":"; }

private bool pf_of(Value callee) {
    if !value_is_native(callee) { return pf_host(); }
    Value f = value_as_native(callee).env0;
    if !value_is_int(f) { return pf_host(); }
    return value_as_int(f) != 0;
}

// A path argument must be a string. Coercing instead would turn a stray
// number into a path segment and hide the mistake.
private bool pf_str_arg(VM* vm, Value v, str who) {
    if value_is_string(v) { return true; }
    string m = format("The \"{}\" argument must be of type string", who);
    vm_throw_error(vm, ERR_TYPE, m);
    free(m);
    return false;
}

private bool pf_letter(u8 c) {
    return (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z');
}

private bool pf_absolute(bool win, str p) {
    if p.len == 0 { return false; }
    if pf_is_sep(win, *(p.data)) { return true; }
    if win && p.len >= 3 && pf_letter(*(p.data))
        && *(p.data + 1) == ':' && pf_is_sep(win, *(p.data + 2)) { return true; }
    return false;
}

// Length of the root prefix: "/", "C:\", or a UNC "\\server\share\".
private i32 pf_root_len(bool win, str p) {
    if p.len == 0 { return 0; }
    if win {
        if p.len >= 2 && pf_is_sep(win, *(p.data)) && pf_is_sep(win, *(p.data + 1)) {
            i32 i = 2;
            while i < p.len && !pf_is_sep(win, *(p.data + i)) { i++; }
            if i < p.len { i++; }
            while i < p.len && !pf_is_sep(win, *(p.data + i)) { i++; }
            if i < p.len { i++; }
            return i;
        }
        if p.len >= 3 && pf_letter(*(p.data)) && *(p.data + 1) == ':'
            && pf_is_sep(win, *(p.data + 2)) { return 3; }
    }
    if pf_is_sep(win, *(p.data)) { return 1; }
    return 0;
}

// Trailing separators removed, but a lone root is kept.
private i32 pf_trim_end(bool win, str p) {
    i32 end = p.len;
    while end > 1 && pf_is_sep(win, *(p.data + end - 1)) { end--; }
    return end;
}

private i32 pf_last_sep(bool win, str p, i32 end) {
    i32 last = -1;
    for i32 i = 0; i < end; i++ {
        if pf_is_sep(win, *(p.data + i)) { last = i; }
    }
    return last;
}

// The prefix no segment can be taken from. Beyond pf_root_len this covers the
// drive-relative "C:" form, which names a directory on that drive rather than
// the first segment of a relative path.
private i32 pf_floor(bool win, str p) {
    i32 rl = pf_root_len(win, p);
    if rl > 0 { return rl; }
    if win && p.len >= 2 && pf_letter(*(p.data)) && *(p.data + 1) == ':' { return 2; }
    return 0;
}

// basename stops at the drive prefix only, not at a whole UNC root: node reads
// the share name as the basename of "\\server\share\" even though parse calls
// the same text the root. Matching that means two different floors.
private i32 pf_base_floor(bool win, str p) {
    if win && p.len >= 2 && pf_letter(*(p.data)) && *(p.data + 1) == ':' { return 2; }
    return 0;
}

// Where the extension of a basename starts, or -1. A leading dot names a
// hidden file rather than an extension, and a basename of exactly ".."
// refers to the parent directory rather than carrying one.
private i32 pf_ext_dot(str base) {
    i32 dot = -1;
    for i32 i = 0; i < base.len; i++ {
        if *(base.data + i) == '.' { dot = i; }
    }
    if dot < 1 { return -1; }
    if base.len == 2 && *(base.data) == '.' && *(base.data + 1) == '.' { return -1; }
    return dot;
}

// Collapses `.`/`..`/duplicate separators, preserving an absolute root, a
// Windows drive prefix, and a trailing separator.
private void pf_norm_into(str_buf* out, str p, bool win) {
    i32 mark = out.len;
    i32 n = p.len;
    str root;
    root.data = p.data;
    root.len = 0;
    i32 i = 0;
    // A UNC root names a server and a share and is carried across whole: its
    // leading double separator is part of the root, not a duplicate to fold.
    bool unc = win && n >= 2 && pf_is_sep(win, *(p.data)) && pf_is_sep(win, *(p.data + 1));
    if unc {
        root.len = pf_root_len(win, p);
        i = root.len;
    } else if win && n >= 2 && pf_letter(*(p.data)) && *(p.data + 1) == ':' {
        root.len = 2;
        i = 2;
    }
    bool is_abs = unc || (i < n && pf_is_sep(win, *(p.data + i)));
    Vec<str> segs = vec_new<str>(8);
    while i < n {
        while i < n && pf_is_sep(win, *(p.data + i)) { i++; }
        i32 start = i;
        while i < n && !pf_is_sep(win, *(p.data + i)) { i++; }
        str seg;
        seg.data = p.data + start;
        seg.len = i - start;
        if seg.len == 0 { /* trailing */ }
        else if seg.len == 1 && *(seg.data) == '.' { /* skip */ }
        else if seg.len == 2 && *(seg.data) == '.' && *(seg.data + 1) == '.' {
            if segs.len > 0 {
                str top = vec_get(&segs, segs.len - 1);
                bool top_dd = top.len == 2 && *(top.data) == '.' && *(top.data + 1) == '.';
                if !top_dd { segs.len = segs.len - 1; }
                else if !is_abs { vec_push(&segs, seg); }
            } else if !is_abs { vec_push(&segs, seg); }
        }
        else { vec_push(&segs, seg); }
    }
    if unc {
        // separators inside the root are normalised too, so "//srv/share/"
        // and "\\srv\share\" come out the same
        for i32 k = 0; k < root.len; k++ {
            u8 c = *(root.data + k);
            str_buf_add_byte(out, pf_is_sep(win, c) ? pf_sep_ch(win) : c);
        }
        if root.len > 0 && !pf_is_sep(win, *(root.data + root.len - 1)) {
            str_buf_add_byte(out, pf_sep_ch(win));
        }
    } else {
        if root.len > 0 { str_buf_add(out, root); }
        if is_abs { str_buf_add_byte(out, pf_sep_ch(win)); }
    }
    for i32 k = 0; k < segs.len; k++ {
        if k > 0 { str_buf_add_byte(out, pf_sep_ch(win)); }
        str_buf_add(out, vec_get(&segs, k));
    }
    bool had_trail = n > 0 && pf_is_sep(win, *(p.data + n - 1));
    if had_trail && segs.len > 0 { str_buf_add_byte(out, pf_sep_ch(win)); }
    if out.len == mark { str_buf_add(out, "."); }
    vec_free(&segs);
}

private Value nat_path_dirname(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    bool win = pf_of(callee);
    Value pv = arg_at(args, argc, 0);
    if !pf_str_arg(vm, pv, "path") { return value_undefined(); }
    vm_push(vm, pv);
    str p = sview(pv);
    i32 floor = pf_floor(win, p);
    i32 end = pf_trim_end(win, p);
    i32 last = pf_last_sep(win, p, end);
    str d;
    d.data = p.data;
    Value r;
    if floor > 0 && (end <= floor || last < floor) {
        // nothing above the root to name, so the root is its own parent
        d.len = floor;
        r = new_str(vm, d);
    } else if last < 0 { r = new_str(vm, "."); }
    else {
        // last == 0 keeps the input's own leading separator (Node preserves
        // separator style; "/" -> "/", "\\" -> "\\").
        d.len = last == 0 ? 1 : last;
        r = new_str(vm, d);
    }
    vm_pop(vm);
    return r;
}

private Value nat_path_basename(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    bool win = pf_of(callee);
    Value pv = arg_at(args, argc, 0);
    if !pf_str_arg(vm, pv, "path") { return value_undefined(); }
    Value ev = arg_at(args, argc, 1);
    if !value_is_undefined(ev) && !pf_str_arg(vm, ev, "suffix") { return value_undefined(); }
    vm_push(vm, pv);
    str p = sview(pv);
    i32 end = pf_trim_end(win, p);
    i32 last = pf_last_sep(win, p, end);
    // the root is never part of a basename, so a path that is only a root has
    // none at all
    i32 start = last + 1;
    i32 floor = pf_base_floor(win, p);
    if start < floor { start = floor; }
    if end < start { end = start; }
    str base;
    base.data = p.data + start;
    base.len = end - start;
    if value_is_string(ev) {
        str ext = sview(ev);
        if ext.len > 0 && ext.len < base.len {
            bool match = true;
            for i32 i = 0; i < ext.len; i++ {
                if *(base.data + base.len - ext.len + i) != *(ext.data + i) { match = false; break; }
            }
            if match { base.len = base.len - ext.len; }
        }
    }
    Value r = new_str(vm, base);
    vm_pop(vm);
    return r;
}

private Value nat_path_extname(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    bool win = pf_of(callee);
    Value pv = arg_at(args, argc, 0);
    if !pf_str_arg(vm, pv, "path") { return value_undefined(); }
    vm_push(vm, pv);
    str p = sview(pv);
    i32 end = pf_trim_end(win, p);
    i32 start = pf_last_sep(win, p, end) + 1;
    str base;
    base.data = p.data + start;
    base.len = end - start;
    i32 dot = pf_ext_dot(base);
    str e;
    if dot < 0 { e.data = p.data; e.len = 0; }
    else { e.data = base.data + dot; e.len = base.len - dot; }
    Value r = new_str(vm, e);
    vm_pop(vm);
    return r;
}

private Value nat_path_isabsolute(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    bool win = pf_of(callee);
    Value pv = arg_at(args, argc, 0);
    if !pf_str_arg(vm, pv, "path") { return value_undefined(); }
    return value_bool(pf_absolute(win, sview(pv)));
}

private Value nat_path_normalize(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    bool win = pf_of(callee);
    Value pv = arg_at(args, argc, 0);
    if !pf_str_arg(vm, pv, "path") { return value_undefined(); }
    vm_push(vm, pv);
    str_buf out;
    str_buf_init(&out);
    pf_norm_into(&out, sview(pv), win);
    Value r = new_str(vm, str_buf_to_str(&out));
    str_buf_free(&out);
    vm_pop(vm);
    return r;
}

private Value nat_path_join(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    bool win = pf_of(callee);
    for i32 i = 0; i < argc; i++ {
        if !pf_str_arg(vm, arg_at(args, argc, i), "path") { return value_undefined(); }
    }
    str_buf raw;
    str_buf_init(&raw);
    bool any = false;
    for i32 i = 0; i < argc; i++ {
        str s = sview(arg_at(args, argc, i));
        if s.len > 0 {
            if any { str_buf_add_byte(&raw, pf_sep_ch(win)); }
            str_buf_add(&raw, s);
            any = true;
        }
    }
    str_buf out;
    str_buf_init(&out);
    if !any { str_buf_add(&out, "."); }
    else { pf_norm_into(&out, str_buf_to_str(&raw), win); }
    Value r = new_str(vm, str_buf_to_str(&out));
    str_buf_free(&out);
    str_buf_free(&raw);
    return r;
}

// Accumulates the arguments right-to-left semantics of resolve: a later
// absolute path discards everything before it, and what is left is anchored
// at the current directory.
private void pf_resolve_into(VM* vm, str_buf* out, bool win, Value* args, i32 argc) {
    str_buf acc;
    str_buf_init(&acc);
    bool have_abs = false;
    for i32 i = 0; i < argc; i++ {
        str s = sview(arg_at(args, argc, i));
        if s.len == 0 { continue; }
        if pf_absolute(win, s) {
            acc.len = 0;
            str_buf_add(&acc, s);
            have_abs = true;
        } else {
            if acc.len > 0 { str_buf_add_byte(&acc, pf_sep_ch(win)); }
            str_buf_add(&acc, s);
        }
    }
    Value cwd = os_cwd_str(vm);
    vm_push(vm, cwd);
    str c = sview(cwd);
    str_buf pre;
    str_buf_init(&pre);
    if !have_abs {
        str_buf_add(&pre, c);
        if acc.len > 0 { str_buf_add_byte(&pre, pf_sep_ch(win)); str_buf_add(&pre, str_buf_to_str(&acc)); }
    } else {
        str a = str_buf_to_str(&acc);
        // A root-relative path ("\x") names the root of the current drive, so
        // it still needs that drive from the current directory.
        bool rooted_no_drive = win && a.len > 0 && pf_is_sep(win, *(a.data))
            && !(a.len >= 2 && pf_is_sep(win, *(a.data + 1)));
        if rooted_no_drive && c.len >= 2 && pf_letter(*(c.data)) && *(c.data + 1) == ':' {
            str drive;
            drive.data = c.data;
            drive.len = 2;
            str_buf_add(&pre, drive);
        }
        str_buf_add(&pre, a);
    }
    pf_norm_into(out, str_buf_to_str(&pre), win);
    // a resolved path never ends in a separator unless it is only a root
    str r = str_buf_to_str(out);
    if r.len > pf_root_len(win, r) && pf_is_sep(win, *(r.data + r.len - 1)) { out.len--; }
    str_buf_free(&pre);
    str_buf_free(&acc);
    vm_pop(vm);
}

private Value nat_path_resolve(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    bool win = pf_of(callee);
    for i32 i = 0; i < argc; i++ {
        if !pf_str_arg(vm, arg_at(args, argc, i), "path") { return value_undefined(); }
    }
    str_buf out;
    str_buf_init(&out);
    pf_resolve_into(vm, &out, win, args, argc);
    Value r = new_str(vm, str_buf_to_str(&out));
    str_buf_free(&out);
    return r;
}

private Value nat_path_parse(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    bool win = pf_of(callee);
    Value pv = arg_at(args, argc, 0);
    if !pf_str_arg(vm, pv, "path") { return value_undefined(); }
    JsObject* o = js_new_object(&vm.heap, vm.object_proto);
    vm_push(vm, value_cell(&o.head));
    vm_push(vm, pv);
    str p = sview(pv);
    i32 end = pf_trim_end(win, p);
    i32 last = pf_last_sep(win, p, end);
    str dir;
    if last < 0 { dir.data = p.data; dir.len = 0; }
    else if last == 0 { dir.data = p.data; dir.len = 1; }
    else { dir.data = p.data; dir.len = last; }
    // unlike basename, parse counts a whole UNC root as the root, so a path
    // that is only a root has no base at all
    i32 bstart = last + 1;
    i32 bfloor = pf_floor(win, p);
    if bstart < bfloor { bstart = bfloor; }
    if end < bstart { end = bstart; }
    str base;
    base.data = p.data + bstart;
    base.len = end - bstart;
    i32 dot = pf_ext_dot(base);
    str ext;
    str name;
    if dot < 0 { ext.data = base.data; ext.len = 0; name = base; }
    else { ext.data = base.data + dot; ext.len = base.len - dot; name.data = base.data; name.len = dot; }
    str root;
    root.data = p.data;
    root.len = pf_root_len(win, p);
    // a UNC root is also the directory it names
    if root.len > dir.len { dir.len = root.len; }
    def_value_enum(vm, o, "root", new_str(vm, root));
    def_value_enum(vm, o, "dir", new_str(vm, dir));
    def_value_enum(vm, o, "base", new_str(vm, base));
    def_value_enum(vm, o, "ext", new_str(vm, ext));
    def_value_enum(vm, o, "name", new_str(vm, name));
    vm_pop(vm);   // p's string
    Value r = value_cell(&o.head);
    vm_pop(vm);   // o
    return r;
}

// Reads a string-valued field, or an empty view when absent.
private str pf_field(VM* vm, JsObject* o, str name, Value* keep) {
    str empty;
    empty.data = null;
    empty.len = 0;
    Value v;
    if !js_get_prop(o, bi_atom(vm, name), &v) { return empty; }
    if !value_is_string(v) { return empty; }
    *keep = v;
    return sview(v);
}

private Value nat_path_format(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    bool win = pf_of(callee);
    Value ov = arg_at(args, argc, 0);
    if !value_is_object(ov) {
        vm_throw_error(vm, ERR_TYPE, "The \"pathObject\" argument must be of type object");
        return value_undefined();
    }
    vm_push(vm, ov);
    JsObject* o = value_as_object(ov);
    Value k1 = value_undefined();
    Value k2 = value_undefined();
    Value k3 = value_undefined();
    Value k4 = value_undefined();
    Value k5 = value_undefined();
    str root = pf_field(vm, o, "root", &k1);
    str dir = pf_field(vm, o, "dir", &k2);
    str base = pf_field(vm, o, "base", &k3);
    str name = pf_field(vm, o, "name", &k4);
    str ext = pf_field(vm, o, "ext", &k5);
    str_buf out;
    str_buf_init(&out);
    // `dir` wins over `root`, and `base` over the name/ext pair
    str head = dir.len > 0 ? dir : root;
    str_buf_add(&out, head);
    // a directory that is exactly the root already ends in a separator
    bool same = head.len == root.len && root.len > 0;
    if same {
        for i32 i = 0; i < root.len; i++ {
            if *(head.data + i) != *(root.data + i) { same = false; break; }
        }
    }
    if head.len > 0 && !same { str_buf_add_byte(&out, pf_sep_ch(win)); }
    if base.len > 0 { str_buf_add(&out, base); }
    else { str_buf_add(&out, name); str_buf_add(&out, ext); }
    Value r = new_str(vm, str_buf_to_str(&out));
    str_buf_free(&out);
    vm_pop(vm);
    return r;
}

private bool pf_seg_eq(bool win, str a, str b) {
    if a.len != b.len { return false; }
    for i32 i = 0; i < a.len; i++ {
        u8 ca = *(a.data + i);
        u8 cb = *(b.data + i);
        if win {
            if ca >= 'A' && ca <= 'Z' { ca = cast(u8, ca + 32); }
            if cb >= 'A' && cb <= 'Z' { cb = cast(u8, cb + 32); }
        }
        if ca != cb { return false; }
    }
    return true;
}

private void pf_split(bool win, str p, i32 begin, Vec<str>* segs) {
    i32 i = begin;
    while i < p.len {
        while i < p.len && pf_is_sep(win, *(p.data + i)) { i++; }
        i32 start = i;
        while i < p.len && !pf_is_sep(win, *(p.data + i)) { i++; }
        if i > start {
            str seg;
            seg.data = p.data + start;
            seg.len = i - start;
            vec_push(segs, seg);
        }
    }
}

private Value nat_path_relative(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    bool win = pf_of(callee);
    Value fv = arg_at(args, argc, 0);
    Value tv = arg_at(args, argc, 1);
    if !pf_str_arg(vm, fv, "from") { return value_undefined(); }
    if !pf_str_arg(vm, tv, "to") { return value_undefined(); }
    vm_push(vm, fv);
    vm_push(vm, tv);
    str_buf fb;
    str_buf_init(&fb);
    pf_resolve_into(vm, &fb, win, &fv, 1);
    str_buf tb;
    str_buf_init(&tb);
    pf_resolve_into(vm, &tb, win, &tv, 1);
    str f = str_buf_to_str(&fb);
    str t = str_buf_to_str(&tb);
    str_buf out;
    str_buf_init(&out);
    str froot;
    froot.data = f.data;
    froot.len = pf_root_len(win, f);
    str troot;
    troot.data = t.data;
    troot.len = pf_root_len(win, t);
    if !pf_seg_eq(win, froot, troot) {
        // different roots (another drive or share): nothing relative connects
        // them, so the destination is the answer
        str_buf_add(&out, t);
    } else {
        Vec<str> fs = vec_new<str>(8);
        Vec<str> ts = vec_new<str>(8);
        pf_split(win, f, froot.len, &fs);
        pf_split(win, t, troot.len, &ts);
        i32 common = 0;
        while common < fs.len && common < ts.len
            && pf_seg_eq(win, vec_get(&fs, common), vec_get(&ts, common)) { common++; }
        bool first = true;
        for i32 i = common; i < fs.len; i++ {
            if !first { str_buf_add_byte(&out, pf_sep_ch(win)); }
            str_buf_add(&out, "..");
            first = false;
        }
        for i32 i = common; i < ts.len; i++ {
            if !first { str_buf_add_byte(&out, pf_sep_ch(win)); }
            str_buf_add(&out, vec_get(&ts, i));
            first = false;
        }
        vec_free(&fs);
        vec_free(&ts);
    }
    Value r = new_str(vm, str_buf_to_str(&out));
    str_buf_free(&out);
    str_buf_free(&fb);
    str_buf_free(&tb);
    vm_pop(vm);
    vm_pop(vm);
    return r;
}

// The \\?\ form, which lifts the legacy length limit on Windows paths. The
// posix flavour has no such notion and hands the argument back untouched.
private Value nat_path_tonamespaced(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    bool win = pf_of(callee);
    Value pv = arg_at(args, argc, 0);
    if !win || !value_is_string(pv) { return pv; }
    if sview(pv).len == 0 { return pv; }
    vm_push(vm, pv);
    str_buf res;
    str_buf_init(&res);
    pf_resolve_into(vm, &res, win, &pv, 1);
    str p = str_buf_to_str(&res);
    str_buf out;
    str_buf_init(&out);
    if p.len >= 3 && pf_is_sep(win, *(p.data)) && pf_is_sep(win, *(p.data + 1))
        && *(p.data + 2) != '?' {
        str rest;
        rest.data = p.data + 2;
        rest.len = p.len - 2;
        str_buf_add(&out, "\\\\?\\UNC\\");
        str_buf_add(&out, rest);
    } else if p.len >= 3 && pf_letter(*(p.data)) && *(p.data + 1) == ':'
        && pf_is_sep(win, *(p.data + 2)) {
        str_buf_add(&out, "\\\\?\\");
        str_buf_add(&out, p);
    } else {
        str_buf_add(&out, sview(pv));
    }
    Value r = new_str(vm, str_buf_to_str(&out));
    str_buf_free(&out);
    str_buf_free(&res);
    vm_pop(vm);
    return r;
}

private void def_node_export(VM* vm, JsObject* mod, JsObject* ns, str name, NativeFn f) {
    JsNative* n = js_new_native(&vm.heap, f, name);
    Value v = value_cell(&n.head);
    props_set_desc(&mod.props, bi_atom(vm, name), v, PROP_DEFAULT);
    props_set_desc(&ns.props, bi_atom(vm, name), v, PROP_DEFAULT);
}

private void def_node_value(VM* vm, JsObject* mod, JsObject* ns, str name, Value v) {
    props_set_desc(&mod.props, bi_atom(vm, name), v, PROP_DEFAULT);
    props_set_desc(&ns.props, bi_atom(vm, name), v, PROP_DEFAULT);
}

// Builds a namespace: default = a fresh module object, named exports
// mirrored onto both. The namespace is permanently rooted; the module
// object stays reachable through the namespace's `default` slot.
private JsObject* new_node_module(VM* vm, JsObject** out_mod) {
    JsObject* ns = js_new_object(&vm.heap, null);
    gc_root(&vm.heap, value_cell(&ns.head));
    JsObject* mod = js_new_object(&vm.heap, vm.object_proto);
    props_set_desc(&ns.props, bi_atom(vm, "default"), value_cell(&mod.head), PROP_DEFAULT);
    *out_mod = mod;
    return ns;
}

// --- plugins: natives written in minc, compiled and loaded at require() ---
//
// A plugin is built as its own program and shares no symbols with the
// interpreter, so it reaches everything through the TsmcApi table below.
// That table is a file-level global on purpose: a plugin keeps the pointer
// it is handed, so a stack copy would dangle as soon as registration
// returned.
//
// Every thunk that can allocate roots the Values it was passed first. A
// Value in a thunk's parameter is as invisible to the collector as one in a
// plugin local, and interning a property name allocates.

// What export_fn writes to while a plugin registers.
private struct PluginReg {
    VM* vm;
    JsObject* mod;
    JsObject* ns;
}

private void plug_export(void* regp, str name, TsmcNative f) {
    PluginReg* reg = cast(PluginReg*, regp);
    VM* vm = reg.vm;
    JsNative* n = js_new_native(&vm.heap, cast(NativeFn, f), name);
    Value v = value_cell(&n.head);
    vm_push(vm, v);
    u32 key = bi_atom(vm, name);
    props_set_desc(&reg.mod.props, key, v, PROP_DEFAULT);
    props_set_desc(&reg.ns.props, key, v, PROP_DEFAULT);
    vm_pop(vm);
}

private Value plug_new_string(void* vmp, str s) { return new_str(as_vm(vmp), s); }

private Value plug_new_number(f64 x) { return value_number(x); }

private Value plug_new_undefined() { return value_undefined(); }

private Value plug_new_object(void* vmp) {
    VM* vm = as_vm(vmp);
    JsObject* o = js_new_object(&vm.heap, vm.object_proto);
    return value_cell(&o.head);
}

private Value plug_arg(Value* args, i32 argc, i32 i) { return arg_at(args, argc, i); }

private f64 plug_to_number(void* vmp, Value v) { return vm_to_number(as_vm(vmp), v); }

private void plug_set_prop(void* vmp, Value obj, str name, Value v) {
    if !value_is_object(obj) { return; }
    VM* vm = as_vm(vmp);
    vm_push(vm, v);
    u32 key = bi_atom(vm, name);
    props_set_desc(&value_as_object(obj).props, key, v, PROP_DEFAULT);
    vm_pop(vm);
}

private void plug_push_root(void* vmp, Value v) { vm_push(as_vm(vmp), v); }
private void plug_pop_root(void* vmp) { vm_pop(as_vm(vmp)); }

private void plug_throw_type(void* vmp, str msg) {
    vm_throw_error(as_vm(vmp), ERR_TYPE, msg);
}

private u8* plug_bytes(void* vmp, Value v, i64* len) {
    *len = 0;
    if !value_is_object(v) { return null; }
    JsObject* o = value_as_object(v);
    if (o.obj_flags & OBJF_TYPEDARRAY) == 0 { return null; }
    i32 n = 0;
    u8* p = ta_bytes(o, &n);
    if p == null { return null; }
    *len = cast(i64, n);
    return p;
}

private threadlocal TsmcApi g_plugin_api;
private threadlocal bool g_plugin_api_filled = false;

private TsmcApi* plugin_api() {
    if !g_plugin_api_filled {
        g_plugin_api.abi_version = TSMC_PLUGIN_ABI;
        g_plugin_api.export_fn = &plug_export;
        g_plugin_api.new_string = &plug_new_string;
        g_plugin_api.new_number = &plug_new_number;
        g_plugin_api.new_undefined = &plug_new_undefined;
        g_plugin_api.new_object = &plug_new_object;
        g_plugin_api.arg = &plug_arg;
        g_plugin_api.to_number = &plug_to_number;
        g_plugin_api.set_prop = &plug_set_prop;
        g_plugin_api.push_root = &plug_push_root;
        g_plugin_api.pop_root = &plug_pop_root;
        g_plugin_api.throw_type_error = &plug_throw_type;
        g_plugin_api.bytes = &plug_bytes;
        g_plugin_api_filled = true;
    }
    return &g_plugin_api;
}

// Lets a plugin's register function hang exports on a fresh namespace.
// Returns the module object.
private Value plugin_register_into(VM* vm, TsmcPluginRegFn plugin_register) {
    JsObject* mod = null;
    JsObject* ns = new_node_module(vm, &mod);
    PluginReg reg;
    reg.vm = vm;
    reg.mod = mod;
    reg.ns = ns;
    plugin_register(plugin_api(), &reg);
    return value_cell(&mod.head);
}

// Plugins compiled into the program (tsmc_plugin_abi.mc), by file name.
const i32 PLUGIN_STATIC_MAX = 16;
private str[16] g_static_names;
private TsmcPluginRegFn[16] g_static_regs;
private i32 g_static_n = 0;

// Registers a plugin compiled into the program under `name`, a file name
// such as "spatial.mc". False when the table is full.
bool tsmc_plugin_static(str name, TsmcPluginRegFn reg) {
    if g_static_n >= PLUGIN_STATIC_MAX { return false; }
    g_static_names[g_static_n] = name;
    g_static_regs[g_static_n] = reg;
    g_static_n++;
    return true;
}

// The index of the static plugin whose name ends `spec` after a path
// separator (or is all of it), or -1.
i32 builtins_static_plugin(str spec) {
    for i32 i = 0; i < g_static_n; i++ {
        str n = g_static_names[i];
        if spec.len < n.len { continue; }
        i32 at = spec.len - n.len;
        if at > 0 {
            u8 sep = *(spec.data + at - 1);
            if sep != '/' && sep != '\\' { continue; }
        }
        bool same = true;
        for i32 k = 0; k < n.len; k++ {
            if *(spec.data + at + k) != *(n.data + k) { same = false; break; }
        }
        if same { return i; }
    }
    return -1;
}

str builtins_static_plugin_name(i32 i) { return g_static_names[i]; }

Value builtins_load_static_plugin(VM* vm, i32 i) {
    return plugin_register_into(vm, g_static_regs[i]);
}

// Compiles `path`, refuses it unless its ABI word matches, then lets it hang
// exports on a fresh namespace. Returns the module object, or throws.
//
// The image is never released. A registered native's code pointer travels
// into the GC heap inside a JsNative, and from there into anything the
// script does with the function, so there is no cheap way to know that the
// last reference is gone -- unloading would leave those cells pointing at
// unmapped pages. Load-only sidesteps that; reloading needs an indirection
// the natives can be re-pointed through.
Value builtins_load_plugin(VM* vm, str path) {
    if !plugin_host_ready() {
        vm_throw_error(vm, ERR_TYPE, plugin_host_error());
        return value_undefined();
    }
    void* image = plugin_compile(path);
    if image == null {
        vm_throw_error(vm, ERR_TYPE, plugin_host_error());
        return value_undefined();
    }
    void* pabi = plugin_symbol(image, "tsmc_plugin_abi_version");
    void* preg = plugin_symbol(image, "tsmc_plugin_register");
    if pabi == null || preg == null {
        plugin_release(image);
        vm_throw_error(vm, ERR_TYPE, "not a tsmc plugin: tsmc_plugin_abi_version or tsmc_plugin_register is missing");
        return value_undefined();
    }
    TsmcPluginAbiFn plugin_abi = cast(TsmcPluginAbiFn, pabi);
    if plugin_abi() != TSMC_PLUGIN_ABI {
        plugin_release(image);
        vm_throw_error(vm, ERR_TYPE, "plugin was built against a different tsmc plugin ABI");
        return value_undefined();
    }
    return plugin_register_into(vm, cast(TsmcPluginRegFn, preg));
}

// --- fs: OS layer (dir/type ops; read/write/stat use the file lib) ---

when os(windows) {
    private extern "kernel32.dll" i32 CreateDirectoryA(u8* path, void* sec);
    private extern "kernel32.dll" i32 DeleteFileA(u8* path);
    private extern "kernel32.dll" i32 RemoveDirectoryA(u8* path);
    private extern "kernel32.dll" i32 MoveFileExA(u8* src, u8* dst, u32 flags);
    private extern "kernel32.dll" u32 GetFileAttributesA(u8* path);
    // WIN32_FIND_DATAA: cFileName (u8[260]) at offset 44 after attrs + 3
    // FILETIMEs (24) + size hi/lo (8) + 2 reserved (8).
    struct _FindDataA {
        u32 attrs;
        u32 ct_lo; u32 ct_hi;
        u32 at_lo; u32 at_hi;
        u32 wt_lo; u32 wt_hi;
        u32 sz_hi; u32 sz_lo;
        u32 res0; u32 res1;
        u8[260] name;
        u8[14] altname;
    }
    private extern "kernel32.dll" i64 FindFirstFileA(u8* pattern, _FindDataA* data);
    private extern "kernel32.dll" i32 FindNextFileA(i64 h, _FindDataA* data);
    private extern "kernel32.dll" i32 FindClose(i64 h);
    private bool fs_mkdir1(u8* p) { return CreateDirectoryA(p, null) != 0; }
    private bool fs_rmdir1(u8* p) { return RemoveDirectoryA(p) != 0; }
    private bool fs_unlink1(u8* p) { return DeleteFileA(p) != 0; }
    private bool fs_rename1(u8* a, u8* b) { return MoveFileExA(a, b, 1) != 0; }  // REPLACE_EXISTING
    private bool fs_is_dir(u8* p) {
        u32 a = GetFileAttributesA(p);
        if a == 0xFFFFFFFF { return false; }
        return (a & 0x10) != 0;   // FILE_ATTRIBUTE_DIRECTORY
    }
    // FILETIME 100ns ticks since 1601 -> ms since Unix epoch
    private f64 fs_mtime_ms(u64 mt) { return cast(f64, cast(i64, mt)) / 10000.0 - 11644473600000.0; }
    private void fs_readdir_into(VM* vm, str dir, JsObject* arr) {
        str_buf pat;
        str_buf_init(&pat);
        str_buf_add(&pat, dir);
        str_buf_add_byte(&pat, path_sep_ch());
        str_buf_add_byte(&pat, cast(u8, '*'));
        u8* cpat = str_to_cstr(str_buf_to_str(&pat));
        str_buf_free(&pat);
        _FindDataA fd;
        i64 h = FindFirstFileA(cpat, &fd);
        free(cpat);
        if h == 0 - 1 { return; }   // INVALID_HANDLE_VALUE
        i32 idx = 0;
        while true {
            str name = str_from_cstr(&fd.name[0]);
            bool dot = (name.len == 1 && *(name.data) == '.')
                || (name.len == 2 && *(name.data) == '.' && *(name.data + 1) == '.');
            if !dot { js_array_set(arr, idx, new_str(vm, name)); idx++; }
            if FindNextFileA(h, &fd) == 0 { break; }
        }
        ignore FindClose(h);
    }
}
else when os(wasm) {
    // Sandbox: the host's file view is read-only, so mutations fail and
    // listings are empty. It does say whether a path is a directory.
    // Callers surface the failures as the usual fs errors.
    private bool fs_mkdir1(u8* p) { return false; }
    private bool fs_rmdir1(u8* p) { return false; }
    private bool fs_unlink1(u8* p) { return false; }
    private bool fs_rename1(u8* a, u8* b) { return false; }
    private bool fs_is_dir(u8* p) { return host_is_dir(p) != 0; }
    private f64 fs_mtime_ms(u64 mt) { return cast(f64, cast(i64, mt)) / 1000000.0; }
    private void fs_readdir_into(VM* vm, str dir, JsObject* arr) { }
}
else when os(macos) || os(ios) || os(linux) || os(android) {
    when os(macos) || os(ios) {
        private extern "libSystem.B.dylib" i32 mkdir(u8* path, u32 mode);
        private extern "libSystem.B.dylib" i32 unlink(u8* path);
        private extern "libSystem.B.dylib" i32 rmdir(u8* path);
        private extern "libSystem.B.dylib" i32 rename(u8* old, u8* nw);
        private extern "libSystem.B.dylib" void* opendir(u8* path);
        private extern "libSystem.B.dylib" u8* readdir(void* dp);
        private extern "libSystem.B.dylib" i32 closedir(void* dp);
        // struct dirent (Darwin 64-bit inode): d_name at offset 21.
        private u8* dirent_name(u8* de) { return de + 21; }
    }
    else when os(android) {
        private extern "libc.so" i32 mkdir(u8* path, u32 mode);
        private extern "libc.so" i32 unlink(u8* path);
        private extern "libc.so" i32 rmdir(u8* path);
        private extern "libc.so" i32 rename(u8* old, u8* nw);
        private extern "libc.so" void* opendir(u8* path);
        private extern "libc.so" u8* readdir(void* dp);
        private extern "libc.so" i32 closedir(void* dp);
        // struct dirent (Android/Linux): d_name at offset 19.
        private u8* dirent_name(u8* de) { return de + 19; }
    }
    else {
        private extern "libc.so.6" i32 mkdir(u8* path, u32 mode);
        private extern "libc.so.6" i32 unlink(u8* path);
        private extern "libc.so.6" i32 rmdir(u8* path);
        private extern "libc.so.6" i32 rename(u8* old, u8* nw);
        private extern "libc.so.6" void* opendir(u8* path);
        private extern "libc.so.6" u8* readdir(void* dp);
        private extern "libc.so.6" i32 closedir(void* dp);
        // struct dirent (Linux): d_name (NUL-terminated) at offset 19.
        private u8* dirent_name(u8* de) { return de + 19; }
    }
    private bool fs_mkdir1(u8* p) { return mkdir(p, 511) == 0; }   // 0o777
    private bool fs_rmdir1(u8* p) { return rmdir(p) == 0; }
    private bool fs_unlink1(u8* p) { return unlink(p) == 0; }
    private bool fs_rename1(u8* a, u8* b) { return rename(a, b) == 0; }
    // opendir succeeds only for directories — layout-free type check
    private bool fs_is_dir(u8* p) {
        void* d = opendir(p);
        if d == null { return false; }
        ignore closedir(d);
        return true;
    }
    // ns since Unix epoch -> ms
    private f64 fs_mtime_ms(u64 mt) { return cast(f64, cast(i64, mt)) / 1000000.0; }
    private void fs_readdir_into(VM* vm, str dir, JsObject* arr) {
        u8* cdir = str_to_cstr(dir);
        void* dp = opendir(cdir);
        free(cdir);
        if dp == null { return; }
        i32 idx = 0;
        while true {
            u8* de = readdir(dp);
            if de == null { break; }
            str name = str_from_cstr(dirent_name(de));
            bool dot = (name.len == 1 && *(name.data) == '.')
                || (name.len == 2 && *(name.data) == '.' && *(name.data + 1) == '.');
            if !dot { js_array_set(arr, idx, new_str(vm, name)); idx++; }
        }
        ignore closedir(dp);
    }
}
else when os(uefi) {
    // Reading and writing files needs nothing from here: open, read,
    // write, close and remove cross over as runtime contract calls, and
    // the builtins above use them directly. Directories do not cross
    // over, so they go through whatever the embedder attached. With
    // nothing attached the view is flat and these report failure, which
    // is the same answer a read-only file view gives.
    private bool fs_mkdir1(u8* p) { return uefi_mkdir(p); }
    private bool fs_rmdir1(u8* p) { return uefi_rmdir(p); }
    private bool fs_unlink1(u8* p) { return remove(p) == 0; }
    // No rename in the contract. Reporting failure sends the caller down
    // its copy-and-unlink path rather than silently losing the file.
    private bool fs_rename1(u8* a, u8* b) { return false; }
    private bool fs_is_dir(u8* p) { return uefi_is_dir(p); }
    // ns since the Unix epoch -> ms. A target that keeps no stamp reports
    // zero, which surfaces as the epoch rather than as a wrong date.
    private f64 fs_mtime_ms(u64 mt) { return cast(f64, cast(i64, mt)) / 1000000.0; }

    private void fs_readdir_into(VM* vm, str dir, JsObject* arr) {
        u8* cdir = str_to_cstr(dir);
        defer free(cdir);
        noinit u8[256] name;
        i32 idx = 0;
        i32 out = 0;
        while true {
            i32 n = uefi_list(cdir, idx, &name[0], 256);
            if n < 0 { break; }
            idx++;
            bool dot = (n == 1 && name[0] == '.')
                || (n == 2 && name[0] == '.' && name[1] == '.');
            if dot { continue; }
            str nm;
            nm.data = &name[0];
            nm.len = n;
            js_array_set(arr, out, new_str(vm, nm));
            out++;
        }
    }
}
else {
    // No arm for this target. Add a `when os(...)` arm above rather
    // than letting it fall back to another platform's syscalls.
    tsmc_unsupported_target__add_a_when_os_arm _unsupported_fs;
}

// An fs error in node's shape. Callers branch on `.code` far more than on the
// message, and `.path` is how they report which file went wrong, so both are
// set rather than only the text.
private void fs_fail(VM* vm, str code, str desc, str op, str path) {
    str_buf m;
    str_buf_init(&m);
    str_buf_add(&m, code);
    str_buf_add(&m, ": ");
    str_buf_add(&m, desc);
    str_buf_add(&m, ", ");
    str_buf_add(&m, op);
    if path.len > 0 {
        str_buf_add(&m, " '");
        str_buf_add(&m, path);
        str_buf_add(&m, "'");
    }
    Value err = vm_make_error(vm, ERR_ERROR, str_buf_to_str(&m));
    str_buf_free(&m);
    vm_push(vm, err);
    JsObject* eo = value_as_object(err);
    js_set_prop(eo, atom_intern(&vm.atoms, "code"), new_str(vm, code));
    js_set_prop(eo, atom_intern(&vm.atoms, "syscall"), new_str(vm, op));
    if path.len > 0 {
        js_set_prop(eo, atom_intern(&vm.atoms, "path"), new_str(vm, path));
    }
    vm_pop(vm);
    vm_throw(vm, err);
}

private void fs_throw(VM* vm, str op, str path) {
    fs_fail(vm, "ENOENT", "no such file or directory", op, path);
}

private bool fs_path_is_dir(str path) {
    u8* c = str_to_cstr(path);
    bool d = fs_is_dir(c);
    free(c);
    return d;
}

// True when the path names something, directory or not.
// Everything below asks this rather than file_stamp directly, because one
// target cannot answer a stamp at all and has to be served another way.
when os(uefi) {
    private FileStamp fs_stat1(str path) {
        FileStamp r = { .mtime = 0, .size = 0 - 1, .ok = false };
        u8* c = str_to_cstr(path);
        defer free(c);
        if uefi_is_dir(c) {
            r.ok = true;
            r.size = 0;
            return r;
        }
        if file_exists(c) == 0 { return r; }
        r.ok = true;
        // No size call crosses over: the contract carries open, read,
        // write, close and remove and nothing else. Counting the bytes is
        // what is left, and a stat is not a hot path on a machine whose
        // whole file view was baked into its own image.
        i64 fd = open(c, 0);
        if fd == 0 - 1 { return r; }
        noinit u8[4096] buf;
        i64 n = 0;
        while true {
            i32 got = read(fd, &buf[0], 4096);
            if got <= 0 { break; }
            n = n + cast(i64, got);
        }
        ignore close(fd);
        r.size = n;
        return r;
    }
}
else {
    private FileStamp fs_stat1(str path) { return file_stamp(path); }
}

private bool fs_path_exists(str path) {
    return fs_stat1(path).ok || fs_path_is_dir(path);
}

// The directory a path sits in, as a view into it; empty when there is none.
private str fs_parent_of(str path) {
    str p;
    p.data = path.data;
    p.len = 0;
    i32 end = path.len;
    while end > 1 && path_is_sep(*(path.data + end - 1)) { end--; }
    i32 last = -1;
    for i32 i = 0; i < end; i++ {
        if path_is_sep(*(path.data + i)) { last = i; }
    }
    if last <= 0 { return p; }
    p.len = last;
    return p;
}

private i32 fs_dir_count(VM* vm, str path) {
    JsObject* arr = js_new_array(&vm.heap, vm.array_proto);
    vm_push(vm, value_cell(&arr.head));
    fs_readdir_into(vm, path, arr);
    i32 n = arr.elen;
    vm_pop(vm);
    return n;
}

// Removes a file, or a directory and everything under it. Returns false when
// something could not be removed.
private bool fs_rm_tree(VM* vm, str path) {
    if !fs_path_is_dir(path) {
        u8* c = str_to_cstr(path);
        bool ok = fs_unlink1(c);
        free(c);
        return ok;
    }
    JsObject* arr = js_new_array(&vm.heap, vm.array_proto);
    vm_push(vm, value_cell(&arr.head));
    fs_readdir_into(vm, path, arr);
    bool ok = true;
    for i32 i = 0; i < arr.elen; i++ {
        Value nv = js_array_get(arr, i);
        if !value_is_string(nv) { continue; }
        str_buf child;
        str_buf_init(&child);
        str_buf_add(&child, path);
        str_buf_add_byte(&child, path_sep_ch());
        str_buf_add(&child, sview(nv));
        if !fs_rm_tree(vm, str_buf_to_str(&child)) { ok = false; }
        str_buf_free(&child);
    }
    vm_pop(vm);
    if !ok { return false; }
    u8* c = str_to_cstr(path);
    bool r = fs_rmdir1(c);
    free(c);
    return r;
}

private Value nat_fs_copy_file(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    str src = path_arg(vm, args, argc, 0);
    str dst = path_arg(vm, args, argc, 1);
    FileData fd = file_read(src);
    if fd.data == null {
        fs_fail(vm, "ENOENT", "no such file or directory", "copyfile", src);
        vm_pop(vm);
        vm_pop(vm);
        return value_undefined();
    }
    bool ok = file_write(dst, fd);
    free(fd.data);
    if !ok { fs_fail(vm, "ENOENT", "no such file or directory", "copyfile", dst); }
    vm_pop(vm);
    vm_pop(vm);
    return value_undefined();
}

private Value nat_fs_rm(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    str path = path_arg(vm, args, argc, 0);
    bool recursive = false;
    bool force = false;
    Value opts = arg_at(args, argc, 1);
    if value_is_object(opts) {
        Value v;
        if vm_get_prop_value(vm, opts, bi_atom(vm, "recursive"), &v) { recursive = js_truthy(v); }
        if vm_get_prop_value(vm, opts, bi_atom(vm, "force"), &v) { force = js_truthy(v); }
    }
    if !fs_path_exists(path) {
        // `force` is exactly the "it is fine if it was not there" switch
        if !force { fs_fail(vm, "ENOENT", "no such file or directory", "stat", path); }
        vm_pop(vm);
        return value_undefined();
    }
    bool isdir = fs_path_is_dir(path);
    if isdir && !recursive {
        fs_fail(vm, "ERR_FS_EISDIR", "is a directory", "rm", path);
        vm_pop(vm);
        return value_undefined();
    }
    if !fs_rm_tree(vm, path) && !force {
        fs_fail(vm, "ENOTEMPTY", "directory not empty", "rm", path);
    }
    vm_pop(vm);
    return value_undefined();
}

private Value nat_fs_access(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    str path = path_arg(vm, args, argc, 0);
    bool ok = fs_path_exists(path);
    if !ok { fs_fail(vm, "ENOENT", "no such file or directory", "access", path); }
    vm_pop(vm);
    return value_undefined();
}

// No symlinks are resolved: the path is normalised and made absolute, which
// is what callers use it for.
private Value nat_fs_realpath(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    str path = path_arg(vm, args, argc, 0);
    if !fs_path_exists(path) {
        fs_fail(vm, "ENOENT", "no such file or directory", "lstat", path);
        vm_pop(vm);
        return value_undefined();
    }
    str_buf out;
    str_buf_init(&out);
    Value[1] a = { arg_at(args, argc, 0) };
    vm_pop(vm);
    pf_resolve_into(vm, &out, pf_host(), &a[0], 1);
    Value r = new_str(vm, str_buf_to_str(&out));
    str_buf_free(&out);
    return r;
}

// Encoding from a string arg or a `{ encoding }` options object; -1 = raw
// bytes (return a Buffer).
private i32 fs_enc_arg(VM* vm, Value v) {
    if value_is_string(v) { return buf_parse_enc(v, ENC_UTF8); }
    if value_is_object(v) {
        Value ev;
        if vm_get_prop_value(vm, v, bi_atom(vm, "encoding"), &ev) && value_is_string(ev) {
            return buf_parse_enc(ev, ENC_UTF8);
        }
    }
    return -1;
}

private Value nat_fs_read_file(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    str path = path_arg(vm, args, argc, 0);
    if fs_path_is_dir(path) {
        str nopath;
        nopath.data = null;
        nopath.len = 0;
        fs_fail(vm, "EISDIR", "illegal operation on a directory", "read", nopath);
        vm_pop(vm);
        return value_undefined();
    }
    FileData fd = file_read(path);
    if fd.data == null {
        fs_throw(vm, "open", path);
        vm_pop(vm);
        return value_undefined();
    }
    i32 enc = fs_enc_arg(vm, arg_at(args, argc, 1));
    JsObject* b = value_as_object(buf_from_bytes(vm, fd.data, cast(i32, fd.len)));
    free(fd.data);
    Value r;
    if enc >= 0 { r = bytes_to_str(vm, b, enc, 0, buf_len(b)); }
    else { r = value_cell(&b.head); }
    vm_pop(vm);
    return r;
}

// Fills `out` with the bytes of a string/Buffer `data` under `enc`.
private void fs_data_bytes(VM* vm, str_buf* out, Value data, i32 enc) {
    if is_bytes_like(data) {
        JsObject* b = value_as_object(data);
        i32 n = buf_len(b);
        for i32 i = 0; i < n; i++ { str_buf_add_byte(out, cast(u8, buf_byte(b, i))); }
    } else {
        Value s = js_to_string_value(vm, data);
        vm_push(vm, s);
        str_to_bytes(out, sview(s), enc);
        vm_pop(vm);
    }
}

private Value nat_fs_write_file(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    str path = path_arg(vm, args, argc, 0);
    i32 enc = buf_parse_enc(arg_at(args, argc, 2), ENC_UTF8);
    str_buf bytes;
    str_buf_init(&bytes);
    fs_data_bytes(vm, &bytes, arg_at(args, argc, 1), enc);
    FileData fd;
    fd.data = bytes.data;
    fd.len = bytes.len;
    bool ok = file_write(path, fd);
    // a zero-length write reports failure even where the file was created, so
    // confirm before turning that into an error
    if !ok && bytes.len == 0 { ok = fs_stat1(path).ok; }
    str_buf_free(&bytes);
    if !ok { fs_throw(vm, "open", path); }
    vm_pop(vm);
    return value_undefined();
}

private Value nat_fs_append_file(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    str path = path_arg(vm, args, argc, 0);
    i32 enc = buf_parse_enc(arg_at(args, argc, 2), ENC_UTF8);
    str_buf bytes;
    str_buf_init(&bytes);
    FileData old = file_read(path);
    if old.data != null {
        str_buf_add_bytes(&bytes, old.data, cast(i32, old.len));
        free(old.data);
    }
    fs_data_bytes(vm, &bytes, arg_at(args, argc, 1), enc);
    FileData fd;
    fd.data = bytes.data;
    fd.len = bytes.len;
    bool ok = file_write(path, fd);
    if !ok && bytes.len == 0 { ok = fs_stat1(path).ok; }
    str_buf_free(&bytes);
    if !ok { fs_throw(vm, "open", path); }
    vm_pop(vm);
    return value_undefined();
}

// Existence is decided by the same stat the fs.stat family uses, rather than
// the file_exists builtin. On Windows that builtin intermittently reported a
// present file as absent -- rare enough to read as a flaky test, but it makes a
// server serve the wrong page now and then, since a missing index.md silently
// becomes a directory listing. file_stamp has not reproduced the fault, and
// this keeps existsSync and statSync answering from one source.
private Value nat_fs_exists(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    str path = path_arg(vm, args, argc, 0);
    bool ok = fs_stat1(path).ok;
    vm_pop(vm);
    return value_bool(ok);
}

private Value nat_fs_unlink(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    str path = path_arg(vm, args, argc, 0);
    u8* c = str_to_cstr(path);
    bool ok = fs_unlink1(c);
    free(c);
    if !ok { fs_throw(vm, "unlink", path); }
    vm_pop(vm);
    return value_undefined();
}

private Value nat_fs_rename(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    str src = path_arg(vm, args, argc, 0);
    str dst = path_arg(vm, args, argc, 1);
    u8* cf = str_to_cstr(src);
    u8* ct = str_to_cstr(dst);
    bool ok = fs_rename1(cf, ct);
    free(cf);
    free(ct);
    if !ok { fs_throw(vm, "rename", src); }
    vm_pop(vm);   // dst
    vm_pop(vm);   // src
    return value_undefined();
}

private Value nat_fs_mkdir(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    str path = path_arg(vm, args, argc, 0);
    bool recursive = false;
    Value opts = arg_at(args, argc, 1);
    if value_is_object(opts) {
        Value rv;
        if vm_get_prop_value(vm, opts, bi_atom(vm, "recursive"), &rv) { recursive = js_truthy(rv); }
    }
    if !recursive {
        // a plain mkdir says which of the two things went wrong
        if fs_path_exists(path) {
            fs_fail(vm, "EEXIST", "file already exists", "mkdir", path);
            vm_pop(vm);
            return value_undefined();
        }
        str parent = fs_parent_of(path);
        if parent.len > 0 && !fs_path_exists(parent) {
            fs_throw(vm, "mkdir", path);
            vm_pop(vm);
            return value_undefined();
        }
    }
    if recursive {
        // create each ancestor in turn; ignore already-exists failures
        for i32 i = 1; i <= path.len; i++ {
            bool at_end = i == path.len;
            if at_end || path_is_sep(*(path.data + i)) {
                if i == 0 { continue; }
                str pre;
                pre.data = path.data;
                pre.len = i;
                u8* c = str_to_cstr(pre);
                ignore fs_mkdir1(c);
                free(c);
            }
        }
    } else {
        u8* c = str_to_cstr(path);
        ignore fs_mkdir1(c);
        free(c);
    }
    vm_pop(vm);
    return value_undefined();
}

private Value nat_fs_stat_isfile(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    Value d;
    if vm_get_prop_value(as_vm(vmp), thisv, bi_atom(as_vm(vmp), "isDirectory_"), &d) {
        return value_bool(!js_truthy(d));
    }
    return value_bool(true);
}
private Value nat_fs_stat_isdir(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    Value d;
    if vm_get_prop_value(as_vm(vmp), thisv, bi_atom(as_vm(vmp), "isDirectory_"), &d) {
        return value_bool(js_truthy(d));
    }
    return value_bool(false);
}

private Value nat_fs_readdir(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    str path = path_arg(vm, args, argc, 0);
    if !fs_path_is_dir(path) {
        if fs_path_exists(path) {
            fs_fail(vm, "ENOTDIR", "not a directory", "scandir", path);
        } else {
            fs_fail(vm, "ENOENT", "no such file or directory", "scandir", path);
        }
        vm_pop(vm);
        return value_undefined();
    }
    bool with_types = false;
    Value opts = arg_at(args, argc, 1);
    if value_is_object(opts) {
        Value v;
        if vm_get_prop_value(vm, opts, bi_atom(vm, "withFileTypes"), &v) { with_types = js_truthy(v); }
    }
    JsObject* arr = js_new_array(&vm.heap, vm.array_proto);
    vm_push(vm, value_cell(&arr.head));
    fs_readdir_into(vm, path, arr);
    if with_types {
        // each name becomes a Dirent: the caller asked which entries are
        // directories, which otherwise costs a stat per name
        for i32 i = 0; i < arr.elen; i++ {
            Value nv = js_array_get(arr, i);
            if !value_is_string(nv) { continue; }
            str_buf child;
            str_buf_init(&child);
            str_buf_add(&child, path);
            str_buf_add_byte(&child, path_sep_ch());
            str_buf_add(&child, sview(nv));
            bool isdir = fs_path_is_dir(str_buf_to_str(&child));
            str_buf_free(&child);
            JsObject* de = js_new_object(&vm.heap, vm.object_proto);
            vm_push(vm, value_cell(&de.head));
            def_value_enum(vm, de, "name", nv);
            def_value_enum(vm, de, "parentPath", new_str(vm, path));
            js_set_prop(de, bi_atom(vm, "isDirectory_"), value_bool(isdir));
            def_method(vm, de, "isFile", &nat_fs_stat_isfile);
            def_method(vm, de, "isDirectory", &nat_fs_stat_isdir);
            js_array_set(arr, i, value_cell(&de.head));
            vm_pop(vm);
        }
    }
    Value r = value_cell(&arr.head);
    vm_pop(vm);   // arr
    vm_pop(vm);   // path
    return r;
}

private Value nat_fs_rmdir(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    str path = path_arg(vm, args, argc, 0);
    u8* c = str_to_cstr(path);
    bool ok = fs_rmdir1(c);
    free(c);
    if !ok {
        if !fs_path_exists(path) { fs_throw(vm, "rmdir", path); }
        else { fs_fail(vm, "ENOTEMPTY", "directory not empty", "rmdir", path); }
    }
    vm_pop(vm);
    return value_undefined();
}

private Value nat_fs_stat(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    str path = path_arg(vm, args, argc, 0);
    FileStamp st = fs_stat1(path);
    if !st.ok {
        fs_throw(vm, "stat", path);
        vm_pop(vm);
        return value_undefined();
    }
    u8* c = str_to_cstr(path);
    bool isdir = fs_is_dir(c);
    free(c);
    vm_pop(vm);
    JsObject* o = js_new_object(&vm.heap, vm.object_proto);
    vm_push(vm, value_cell(&o.head));
    def_value_enum(vm, o, "size", value_number(cast(f64, st.size)));
    def_value_enum(vm, o, "mtimeMs", value_number(fs_mtime_ms(st.mtime)));
    // node exposes both spellings, and code that formats a timestamp reaches
    // for the Date one
    JsObject* mt = js_new_object(&vm.heap, vm_date_proto(vm));
    js_set_prop(mt, bi_atom(vm, "%t"), value_number(fs_mtime_ms(st.mtime)));
    // node exposes both spellings; code that formats a timestamp wants the
    // Date one
    def_value_enum(vm, o, "mtime", value_cell(&mt.head));
    props_set_desc(&o.props, bi_atom(vm, "isDirectory_"), value_bool(isdir), 0);  // hidden flag
    def_method(vm, o, "isFile", &nat_fs_stat_isfile);
    def_method(vm, o, "isDirectory", &nat_fs_stat_isdir);
    Value r = value_cell(&o.head);
    vm_pop(vm);
    return r;
}

// --- fs async: promise + callback wrappers over the sync cores ---
//
// Each sync native returns a result and sets vm.has_pending on throw. The
// async wrappers run the sync core, then turn its result / pending error
// into a settled Promise (fs.promises) or a scheduled (err, value)
// callback (fs.readFile etc.).

private Value fs_promise_of(VM* vm, Value r) {
    i32 rm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, r);
    Value p = vm_promise_new(vm);
    gc_root(&vm.heap, p);
    if vm.has_pending {
        Value err = vm.pending;
        vm.has_pending = false;
        vm.pending = value_undefined();
        gc_root(&vm.heap, err);
        vm_promise_settle(vm, p, err, true);
    } else {
        vm_promise_settle(vm, p, r, false);
    }
    gc_root_reset(&vm.heap, rm);
    return p;
}

// Runs a sync fs native over `args` and wraps the outcome in a Promise.
// The error every abort-aware call rejects with: node's own AbortError, which
// carries a code as well as a name.
private Value make_abort_error(VM* vm) {
    i32 rm = gc_root_mark(&vm.heap);
    Value e = vm_make_error(vm, ERR_ERROR, "The operation was aborted");
    gc_root(&vm.heap, e);
    if value_is_object(e) {
        props_set_desc(&value_as_object(e).props, bi_atom(vm, "name"),
            new_str(vm, "AbortError"), PROP_DEFAULT);
        props_set_desc(&value_as_object(e).props, bi_atom(vm, "code"),
            new_str(vm, "ABORT_ERR"), PROP_DEFAULT);
    }
    gc_root_reset(&vm.heap, rm);
    return e;
}

// An options object carrying an already-aborted signal, which every fs
// promise honours by refusing to start.
private bool opts_aborted(VM* vm, Value* args, i32 argc) {
    if argc == 0 { return false; }
    Value last = *(args + argc - 1);
    if !value_is_object(last) { return false; }
    Value sig;
    if !vm_get_prop_value(vm, last, bi_atom(vm, "signal"), &sig) { return false; }
    if !value_is_object(sig) { return false; }
    Value ab;
    if !vm_get_prop_value(vm, sig, bi_atom(vm, "aborted"), &ab) { return false; }
    return js_truthy(ab);
}

// `abortable` is the handful of calls that take a signal in their options:
// the others are not abort-aware, and a missing file still reports itself.
private Value fs_promise_run(VM* vm, NativeFn sync, Value callee, Value* args, i32 argc, bool abortable) {
    if abortable && opts_aborted(vm, args, argc) {
        i32 rm = gc_root_mark(&vm.heap);
        Value p = vm_promise_new(vm);
        gc_root(&vm.heap, p);
        vm_promise_settle(vm, p, make_abort_error(vm), true);
        gc_root_reset(&vm.heap, rm);
        return p;
    }
    Value r = sync(cast(void*, vm), callee, value_undefined(), args, argc);
    return fs_promise_of(vm, r);
}

// Invokes cb(err, value) later (env0 = cb, env1 = err, env2 = value).
private Value nat_fs_cb_invoke(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsNative* me = value_as_native(callee);
    Value[2] a;
    a[0] = me.env1;
    a[1] = me.env2;
    ignore vm_call_value(vm, me.env0, value_undefined(), &a[0], 2);
    return value_undefined();
}

// Schedules cb(err, value) as a microtask (fs callbacks are asynchronous).
private void fs_schedule_cb(VM* vm, Value cb, Value err, Value value) {
    i32 rm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, cb);
    gc_root(&vm.heap, err);
    gc_root(&vm.heap, value);
    JsNative* inv = js_new_native(&vm.heap, &nat_fs_cb_invoke, "");
    gc_barrier(&inv.head, cb);
    inv.env0 = cb;
    gc_barrier(&inv.head, err);
    inv.env1 = err;
    gc_barrier(&inv.head, value);
    inv.env2 = value;
    gc_root(&vm.heap, value_cell(&inv.head));
    Value p = vm_promise_new(vm);
    gc_root(&vm.heap, p);
    vm_promise_settle(vm, p, value_undefined(), false);
    ignore vm_promise_then(vm, p, value_cell(&inv.head), value_undefined());
    gc_root_reset(&vm.heap, rm);
}

// Runs a sync fs native over (args minus the trailing callback), then
// schedules cb(err, result).
private Value fs_cb_run(VM* vm, NativeFn sync, Value callee, Value* args, i32 argc) {
    if argc == 0 { return value_undefined(); }
    Value cb = *(args + argc - 1);
    Value r = sync(cast(void*, vm), callee, value_undefined(), args, argc - 1);
    Value err = value_null();
    Value val = r;
    if vm.has_pending {
        err = vm.pending;
        vm.has_pending = false;
        vm.pending = value_undefined();
        val = value_undefined();
    }
    if value_is_callable(cb) { fs_schedule_cb(vm, cb, err, val); }
    return value_undefined();
}

private Value nat_fsp_read_file(void* vmp, Value callee, Value thisv, Value* args, i32 argc) { return fs_promise_run(as_vm(vmp), &nat_fs_read_file, callee, args, argc, true); }
private Value nat_fsp_write_file(void* vmp, Value callee, Value thisv, Value* args, i32 argc) { return fs_promise_run(as_vm(vmp), &nat_fs_write_file, callee, args, argc, true); }
private Value nat_fsp_append_file(void* vmp, Value callee, Value thisv, Value* args, i32 argc) { return fs_promise_run(as_vm(vmp), &nat_fs_append_file, callee, args, argc, true); }
private Value nat_fsp_mkdir(void* vmp, Value callee, Value thisv, Value* args, i32 argc) { return fs_promise_run(as_vm(vmp), &nat_fs_mkdir, callee, args, argc, false); }
private Value nat_fsp_readdir(void* vmp, Value callee, Value thisv, Value* args, i32 argc) { return fs_promise_run(as_vm(vmp), &nat_fs_readdir, callee, args, argc, false); }
private Value nat_fsp_rmdir(void* vmp, Value callee, Value thisv, Value* args, i32 argc) { return fs_promise_run(as_vm(vmp), &nat_fs_rmdir, callee, args, argc, false); }
private Value nat_fsp_unlink(void* vmp, Value callee, Value thisv, Value* args, i32 argc) { return fs_promise_run(as_vm(vmp), &nat_fs_unlink, callee, args, argc, false); }
private Value nat_fsp_rename(void* vmp, Value callee, Value thisv, Value* args, i32 argc) { return fs_promise_run(as_vm(vmp), &nat_fs_rename, callee, args, argc, false); }
private Value nat_fsp_stat(void* vmp, Value callee, Value thisv, Value* args, i32 argc) { return fs_promise_run(as_vm(vmp), &nat_fs_stat, callee, args, argc, false); }

private Value nat_fscb_read_file(void* vmp, Value callee, Value thisv, Value* args, i32 argc) { return fs_cb_run(as_vm(vmp), &nat_fs_read_file, callee, args, argc); }
private Value nat_fscb_write_file(void* vmp, Value callee, Value thisv, Value* args, i32 argc) { return fs_cb_run(as_vm(vmp), &nat_fs_write_file, callee, args, argc); }
private Value nat_fscb_append_file(void* vmp, Value callee, Value thisv, Value* args, i32 argc) { return fs_cb_run(as_vm(vmp), &nat_fs_append_file, callee, args, argc); }
private Value nat_fscb_mkdir(void* vmp, Value callee, Value thisv, Value* args, i32 argc) { return fs_cb_run(as_vm(vmp), &nat_fs_mkdir, callee, args, argc); }
private Value nat_fscb_readdir(void* vmp, Value callee, Value thisv, Value* args, i32 argc) { return fs_cb_run(as_vm(vmp), &nat_fs_readdir, callee, args, argc); }
private Value nat_fscb_rmdir(void* vmp, Value callee, Value thisv, Value* args, i32 argc) { return fs_cb_run(as_vm(vmp), &nat_fs_rmdir, callee, args, argc); }
private Value nat_fscb_unlink(void* vmp, Value callee, Value thisv, Value* args, i32 argc) { return fs_cb_run(as_vm(vmp), &nat_fs_unlink, callee, args, argc); }
private Value nat_fscb_rename(void* vmp, Value callee, Value thisv, Value* args, i32 argc) { return fs_cb_run(as_vm(vmp), &nat_fs_rename, callee, args, argc); }
private Value nat_fscb_stat(void* vmp, Value callee, Value thisv, Value* args, i32 argc) { return fs_cb_run(as_vm(vmp), &nat_fs_stat, callee, args, argc); }

private Value get_prop_or_undef(VM* vm, JsObject* o, str name) {
    Value v;
    if js_get_prop(o, bi_atom(vm, name), &v) { return v; }
    return value_undefined();
}

// The fs.promises object (also the `fs/promises` module's default).
private JsObject* build_fs_promises(VM* vm) {
    JsObject* pr = js_new_object(&vm.heap, vm.object_proto);
    // rooted while the methods are installed: each one allocates, and an
    // object held only in a local is not reachable from anywhere the collector
    // looks
    vm_push(vm, value_cell(&pr.head));
    def_method(vm, pr, "readFile", &nat_fsp_read_file);
    def_method(vm, pr, "writeFile", &nat_fsp_write_file);
    def_method(vm, pr, "appendFile", &nat_fsp_append_file);
    def_method(vm, pr, "mkdir", &nat_fsp_mkdir);
    def_method(vm, pr, "readdir", &nat_fsp_readdir);
    def_method(vm, pr, "rmdir", &nat_fsp_rmdir);
    def_method(vm, pr, "unlink", &nat_fsp_unlink);
    def_method(vm, pr, "rename", &nat_fsp_rename);
    def_method(vm, pr, "stat", &nat_fsp_stat);
    vm_pop(vm);
    return pr;
}

// Namespace for `require('fs/promises')` / `import ... from 'fs/promises'`.
JsObject* builtins_fs_promises_module(VM* vm) {
    if vm.node_fsp_ns != null { return vm.node_fsp_ns; }
    JsObject* ns = js_new_object(&vm.heap, null);
    gc_root(&vm.heap, value_cell(&ns.head));
    vm.node_fsp_ns = ns;
    JsObject* pr = build_fs_promises(vm);
    props_set_desc(&ns.props, bi_atom(vm, "default"), value_cell(&pr.head), PROP_DEFAULT);
    // mirror each promise method as a named export
    props_set_desc(&ns.props, bi_atom(vm, "readFile"), get_prop_or_undef(vm, pr, "readFile"), PROP_DEFAULT);
    props_set_desc(&ns.props, bi_atom(vm, "writeFile"), get_prop_or_undef(vm, pr, "writeFile"), PROP_DEFAULT);
    props_set_desc(&ns.props, bi_atom(vm, "appendFile"), get_prop_or_undef(vm, pr, "appendFile"), PROP_DEFAULT);
    props_set_desc(&ns.props, bi_atom(vm, "mkdir"), get_prop_or_undef(vm, pr, "mkdir"), PROP_DEFAULT);
    props_set_desc(&ns.props, bi_atom(vm, "readdir"), get_prop_or_undef(vm, pr, "readdir"), PROP_DEFAULT);
    props_set_desc(&ns.props, bi_atom(vm, "rmdir"), get_prop_or_undef(vm, pr, "rmdir"), PROP_DEFAULT);
    props_set_desc(&ns.props, bi_atom(vm, "unlink"), get_prop_or_undef(vm, pr, "unlink"), PROP_DEFAULT);
    props_set_desc(&ns.props, bi_atom(vm, "rename"), get_prop_or_undef(vm, pr, "rename"), PROP_DEFAULT);
    props_set_desc(&ns.props, bi_atom(vm, "stat"), get_prop_or_undef(vm, pr, "stat"), PROP_DEFAULT);
    return ns;
}

private JsObject* build_fs_module(VM* vm) {
    JsObject* mod;
    JsObject* ns = new_node_module(vm, &mod);
    def_node_export(vm, mod, ns, "readFileSync", &nat_fs_read_file);
    def_node_export(vm, mod, ns, "writeFileSync", &nat_fs_write_file);
    def_node_export(vm, mod, ns, "appendFileSync", &nat_fs_append_file);
    def_node_export(vm, mod, ns, "existsSync", &nat_fs_exists);
    def_node_export(vm, mod, ns, "mkdirSync", &nat_fs_mkdir);
    def_node_export(vm, mod, ns, "readdirSync", &nat_fs_readdir);
    def_node_export(vm, mod, ns, "rmdirSync", &nat_fs_rmdir);
    def_node_export(vm, mod, ns, "unlinkSync", &nat_fs_unlink);
    def_node_export(vm, mod, ns, "renameSync", &nat_fs_rename);
    def_node_export(vm, mod, ns, "statSync", &nat_fs_stat);
    // nothing here follows symlinks, so lstat and stat see the same thing
    def_node_export(vm, mod, ns, "lstatSync", &nat_fs_stat);
    def_node_export(vm, mod, ns, "copyFileSync", &nat_fs_copy_file);
    def_node_export(vm, mod, ns, "rmSync", &nat_fs_rm);
    def_node_export(vm, mod, ns, "accessSync", &nat_fs_access);
    def_node_export(vm, mod, ns, "realpathSync", &nat_fs_realpath);
    // callback (async) API
    def_node_export(vm, mod, ns, "readFile", &nat_fscb_read_file);
    def_node_export(vm, mod, ns, "writeFile", &nat_fscb_write_file);
    def_node_export(vm, mod, ns, "appendFile", &nat_fscb_append_file);
    def_node_export(vm, mod, ns, "mkdir", &nat_fscb_mkdir);
    def_node_export(vm, mod, ns, "readdir", &nat_fscb_readdir);
    def_node_export(vm, mod, ns, "rmdir", &nat_fscb_rmdir);
    def_node_export(vm, mod, ns, "unlink", &nat_fscb_unlink);
    def_node_export(vm, mod, ns, "rename", &nat_fscb_rename);
    def_node_export(vm, mod, ns, "stat", &nat_fscb_stat);
    // fs.constants: the access-mode bits callers pass to accessSync
    JsObject* consts = js_new_object(&vm.heap, vm.object_proto);
    vm_push(vm, value_cell(&consts.head));
    def_value_enum(vm, consts, "F_OK", value_number(0.0));
    def_value_enum(vm, consts, "R_OK", value_number(4.0));
    def_value_enum(vm, consts, "W_OK", value_number(2.0));
    def_value_enum(vm, consts, "X_OK", value_number(1.0));
    def_node_value(vm, mod, ns, "constants", value_cell(&consts.head));
    vm_pop(vm);

    // fs.promises
    JsObject* pr = build_fs_promises(vm);
    def_node_value(vm, mod, ns, "promises", value_cell(&pr.head));
    return ns;
}

// One flavour's worth of functions. `win` rides along in each native's env0,
// so the same implementations serve path, path.posix and path.win32.
private void def_path_fn(VM* vm, JsObject* mod, JsObject* ns, str name, NativeFn f, bool win) {
    JsNative* n = js_new_native(&vm.heap, f, name);
    n.env0 = value_int(win ? 1 : 0);
    Value v = value_cell(&n.head);
    props_set_desc(&mod.props, bi_atom(vm, name), v, PROP_DEFAULT);
    if ns != null { props_set_desc(&ns.props, bi_atom(vm, name), v, PROP_DEFAULT); }
}

private void fill_path_module(VM* vm, JsObject* mod, JsObject* ns, bool win) {
    def_path_fn(vm, mod, ns, "join", &nat_path_join, win);
    def_path_fn(vm, mod, ns, "resolve", &nat_path_resolve, win);
    def_path_fn(vm, mod, ns, "normalize", &nat_path_normalize, win);
    def_path_fn(vm, mod, ns, "dirname", &nat_path_dirname, win);
    def_path_fn(vm, mod, ns, "basename", &nat_path_basename, win);
    def_path_fn(vm, mod, ns, "extname", &nat_path_extname, win);
    def_path_fn(vm, mod, ns, "isAbsolute", &nat_path_isabsolute, win);
    def_path_fn(vm, mod, ns, "parse", &nat_path_parse, win);
    def_path_fn(vm, mod, ns, "format", &nat_path_format, win);
    def_path_fn(vm, mod, ns, "relative", &nat_path_relative, win);
    def_path_fn(vm, mod, ns, "toNamespacedPath", &nat_path_tonamespaced, win);
    // Each string is stored before the next is allocated: a fresh GC string
    // held only in a local is unrooted, so allocating another can collect it.
    Value sepv = new_str(vm, pf_sep_str(win));
    props_set_desc(&mod.props, bi_atom(vm, "sep"), sepv, PROP_DEFAULT);
    if ns != null { props_set_desc(&ns.props, bi_atom(vm, "sep"), sepv, PROP_DEFAULT); }
    Value delv = new_str(vm, pf_delim_str(win));
    props_set_desc(&mod.props, bi_atom(vm, "delimiter"), delv, PROP_DEFAULT);
    if ns != null { props_set_desc(&ns.props, bi_atom(vm, "delimiter"), delv, PROP_DEFAULT); }
}

private JsObject* build_path_module(VM* vm) {
    JsObject* mod;
    JsObject* ns = new_node_module(vm, &mod);
    fill_path_module(vm, mod, ns, pf_host());

    // The two flavours are reachable from each other and from the host
    // module, and each names itself, so path.posix.posix === path.posix.
    JsObject* px = js_new_object(&vm.heap, vm.object_proto);
    gc_root(&vm.heap, value_cell(&px.head));
    fill_path_module(vm, px, null, false);
    JsObject* w32 = js_new_object(&vm.heap, vm.object_proto);
    gc_root(&vm.heap, value_cell(&w32.head));
    fill_path_module(vm, w32, null, true);
    Value pxv = value_cell(&px.head);
    Value w32v = value_cell(&w32.head);
    for i32 i = 0; i < 3; i++ {
        JsObject* target = i == 0 ? mod : (i == 1 ? px : w32);
        props_set_desc(&target.props, bi_atom(vm, "posix"), pxv, PROP_DEFAULT);
        props_set_desc(&target.props, bi_atom(vm, "win32"), w32v, PROP_DEFAULT);
    }
    props_set_desc(&ns.props, bi_atom(vm, "posix"), pxv, PROP_DEFAULT);
    props_set_desc(&ns.props, bi_atom(vm, "win32"), w32v, PROP_DEFAULT);
    return ns;
}

// --- os: OS layer -----------------------------------------------------------

when os(windows) {
    private extern "msvcrt.dll" u8* getenv(u8* name);
    private extern "kernel32.dll" i32 GetComputerNameA(u8* buf, u32* size);
    struct _SysInfo {
        u16 arch; u16 res; u32 pagesize;
        void* minaddr; void* maxaddr; u64 mask;
        u32 ncpu; u32 proctype; u32 alloc; u16 level; u16 rev;
    }
    private extern "kernel32.dll" void GetSystemInfo(_SysInfo* si);
    private str os_type_str() { return "Windows_NT"; }
    private str os_eol_str() { return "\r\n"; }
    private i32 os_ncpu() { _SysInfo si; GetSystemInfo(&si); return cast(i32, si.ncpu); }
    private bool os_hostname_into(u8* buf, i32 cap) {
        u32 sz = cast(u32, cap);
        return GetComputerNameA(buf, &sz) != 0;
    }
    private u8* os_home() { u8* h = getenv("USERPROFILE"); return h; }
    private u8* os_tmp() { u8* t = getenv("TEMP"); if t == null { t = getenv("TMP"); } return t; }
    private u8* os_user() { return getenv("USERNAME"); }
    private u8* os_shell() { return null; }
    private i32 os_uid() { return 0 - 1; }
    private i32 os_gid() { return 0 - 1; }

    private extern "kernel32.dll" u64 GetTickCount64();
    struct _MemStatus {
        u32 length; u32 memload;
        u64 total_phys; u64 avail_phys;
        u64 total_page; u64 avail_page;
        u64 total_virt; u64 avail_virt; u64 avail_ext;
    }
    private extern "kernel32.dll" i32 GlobalMemoryStatusEx(_MemStatus* m);
    private f64 os_uptime_s() { return cast(f64, GetTickCount64()) / 1000.0; }
    private f64 os_mem(bool want_free) {
        _MemStatus m;
        m.length = cast(u32, sizeof(_MemStatus));
        if GlobalMemoryStatusEx(&m) == 0 { return 0.0; }
        return want_free ? cast(f64, m.avail_phys) : cast(f64, m.total_phys);
    }
    // Windows has no load average. Node reports zeros there.
    private void os_loadavg_into(f64* out) {
        *(out) = 0.0;
        *(out + 1) = 0.0;
        *(out + 2) = 0.0;
    }
    private str os_devnull_str() { return "\\\\.\\nul"; }
}
else when os(wasm) {
    // Sandbox: no environment, no host identity. os.* reports the
    // neutral values the accessors already use for "unknown".
    private str os_type_str() { return "Wasm"; }
    private str os_eol_str() { return "\n"; }
    private i32 os_ncpu() { return 1; }
    private f64 os_uptime_s() { return 0.0; }
    private f64 os_mem(bool want_free) { return 0.0; }
    private void os_loadavg_into(f64* out) {
        *(out) = 0.0;
        *(out + 1) = 0.0;
        *(out + 2) = 0.0;
    }
    private str os_devnull_str() { return "/dev/null"; }
    private bool os_hostname_into(u8* buf, i32 cap) { return false; }
    private u8* os_home() { return null; }
    private u8* os_tmp() { return null; }
    private u8* os_user() { return null; }
    private u8* os_shell() { return null; }
    private i32 os_uid() { return 0 - 1; }
    private i32 os_gid() { return 0 - 1; }
}
else when os(macos) || os(ios) || os(linux) || os(android) {
    when os(macos) || os(ios) {
        private extern "libSystem.B.dylib" u8* getenv(u8* name);
        private extern "libSystem.B.dylib" i32 gethostname(u8* buf, u64 len);
        private extern "libSystem.B.dylib" i64 sysconf(i32 name);
        private extern "libSystem.B.dylib" i32 getuid();
        private extern "libSystem.B.dylib" i32 getgid();
        private extern "libSystem.B.dylib" i32 getloadavg(f64* a, i32 n);
        private str os_type_str() { return "Darwin"; }
        private i32 os_ncpu_name() { return 58; }   // _SC_NPROCESSORS_ONLN (Darwin)
        private i32 os_physpages_name() { return 200; }   // _SC_PHYS_PAGES (Darwin)
        private i32 os_avpages_name() { return 0 - 1; }   // Darwin has no _SC_AVPHYS_PAGES
        private i32 os_pagesize_name() { return 29; }     // _SC_PAGESIZE (Darwin)
    }
    else when os(android) {
        private extern "libc.so" u8* getenv(u8* name);
        private extern "libc.so" i32 gethostname(u8* buf, u64 len);
        private extern "libc.so" i64 sysconf(i32 name);
        private extern "libc.so" i32 getuid();
        private extern "libc.so" i32 getgid();
        private extern "libc.so" i32 getloadavg(f64* a, i32 n);
        private str os_type_str() { return "Linux"; }
        private i32 os_ncpu_name() { return 84; }   // _SC_NPROCESSORS_ONLN (Linux)
        private i32 os_physpages_name() { return 85; }   // _SC_PHYS_PAGES (Linux)
        private i32 os_avpages_name() { return 86; }     // _SC_AVPHYS_PAGES (Linux)
        private i32 os_pagesize_name() { return 30; }    // _SC_PAGESIZE (Linux)
    }
    else {
        private extern "libc.so.6" u8* getenv(u8* name);
        private extern "libc.so.6" i32 gethostname(u8* buf, u64 len);
        private extern "libc.so.6" i64 sysconf(i32 name);
        private extern "libc.so.6" i32 getuid();
        private extern "libc.so.6" i32 getgid();
        private extern "libc.so.6" i32 getloadavg(f64* a, i32 n);
        private str os_type_str() { return "Linux"; }
        private i32 os_ncpu_name() { return 84; }   // _SC_NPROCESSORS_ONLN (Linux)
        private i32 os_physpages_name() { return 85; }   // _SC_PHYS_PAGES (Linux)
        private i32 os_avpages_name() { return 86; }     // _SC_AVPHYS_PAGES (Linux)
        private i32 os_pagesize_name() { return 30; }    // _SC_PAGESIZE (Linux)
    }
    private str os_eol_str() { return "\n"; }
    private i32 os_ncpu() { i64 n = sysconf(os_ncpu_name()); if n < 1 { return 1; } return cast(i32, n); }
    // CLOCK_MONOTONIC runs from boot here, so the monotonic clock is uptime.
    private f64 os_uptime_s() { return cast(f64, vm_clock_ns()) / 1000000000.0; }
    private f64 os_mem(bool want_free) {
        i32 name = want_free ? os_avpages_name() : os_physpages_name();
        if name < 0 { return 0.0; }
        i64 pages = sysconf(name);
        i64 psize = sysconf(os_pagesize_name());
        if pages < 0 || psize < 0 { return 0.0; }
        return cast(f64, pages) * cast(f64, psize);
    }
    private void os_loadavg_into(f64* out) {
        *(out) = 0.0;
        *(out + 1) = 0.0;
        *(out + 2) = 0.0;
        ignore getloadavg(out, 3);
    }
    private str os_devnull_str() { return "/dev/null"; }
    private bool os_hostname_into(u8* buf, i32 cap) { return gethostname(buf, cast(u64, cap)) == 0; }
    private u8* os_home() { return getenv("HOME"); }
    private u8* os_tmp() { return getenv("TMPDIR"); }
    private u8* os_user() { return getenv("USER"); }
    private u8* os_shell() { return getenv("SHELL"); }
    private i32 os_uid() { return getuid(); }
    private i32 os_gid() { return getgid(); }
}
else when os(uefi) {
    // Two of these are real: the machine says how many cores it brought
    // up, and the monotonic counter says how long ago that was. The rest
    // describe an identity this target does not have, and report the
    // neutral values the accessors already use for "unknown" rather than
    // inventing a user or a hostname.
    private str os_type_str() { return "Uefi"; }
    private str os_eol_str() { return "\n"; }
    private i32 os_ncpu() { return cpu_count(); }

    private f64 os_uptime_s() {
        i64 f = qpf();
        if f == 0 { return 0.0; }
        return cast(f64, qpc()) / cast(f64, f);
    }

    // The runtime cannot see machine memory, but whoever handed it the
    // machine can. Still 0 when the embedder declines to answer, which
    // is the honest report rather than a guess.
    private f64 os_mem(bool want_free) {
        i64 v = want_free ? uefi_mem_free() : uefi_mem_total();
        return cast(f64, v);
    }

    private void os_loadavg_into(f64* out) {
        *(out) = 0.0;
        *(out + 1) = 0.0;
        *(out + 2) = 0.0;
    }

    private str os_devnull_str() { return "/dev/null"; }
    private bool os_hostname_into(u8* buf, i32 cap) { return false; }
    private u8* os_home() { return null; }
    private u8* os_tmp() { return null; }
    private u8* os_user() { return null; }
    private u8* os_shell() { return null; }
    private i32 os_uid() { return 0 - 1; }
    private i32 os_gid() { return 0 - 1; }
}
else {
    // No arm for this target. Add a `when os(...)` arm above rather
    // than letting it fall back to another platform's syscalls.
    tsmc_unsupported_target__add_a_when_os_arm _unsupported_os;
}

private Value os_cstr_or_empty(VM* vm, u8* c) {
    if c == null { return new_str(vm, ""); }
    return new_str(vm, str_from_cstr(c));
}

private Value nat_os_platform(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return new_str(as_vm(vmp), os_platform_name());
}
private Value nat_os_arch(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return new_str(as_vm(vmp), os_arch_name());
}
private Value nat_os_type(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return new_str(as_vm(vmp), os_type_str());
}
private Value nat_os_endianness(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return new_str(as_vm(vmp), "LE");
}
private Value nat_os_homedir(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return os_cstr_or_empty(as_vm(vmp), os_home());
}
private Value nat_os_tmpdir(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    u8* t = os_tmp();
    when os(windows) { if t == null { t = cast(u8*, str_to_cstr(".")); } }
    str s;
    if t == null { s = "/tmp"; } else { s = str_from_cstr(t); }
    i32 end = s.len;   // Node trims a trailing separator (except a bare root)
    while end > 1 && path_is_sep(*(s.data + end - 1)) { end--; }
    s.len = end;
    return new_str(vm, s);
}
private Value nat_os_hostname(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    u8[256] buf;
    if os_hostname_into(&buf[0], 256) { return new_str(vm, str_from_cstr(&buf[0])); }
    return new_str(vm, "");
}
private Value nat_os_uptime(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return value_number(os_uptime_s());
}

// os.machine() -- not a Node function. Node has no notion of a program
// that is the whole machine, so there is nothing to be compatible with:
// this returns whatever the embedder says it is running on, as a JSON
// string, or "" where nobody is answering.
private Value nat_os_machine(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = cast(VM*, vmp);
    when os(uefi) {
        noinit u8[2048] buf;
        i32 n = uefi_machine(&buf[0], 2048);
        if n <= 0 { return new_str(vm, ""); }
        return new_str(vm, str_from(&buf[0], n));
    } else {
        return new_str(vm, "");
    }
}

private Value nat_os_totalmem(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return value_number(os_mem(false));
}

private Value nat_os_freemem(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return value_number(os_mem(true));
}

private Value nat_os_loadavg(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    f64[3] la;
    os_loadavg_into(&la[0]);
    JsObject* arr = js_new_array(&vm.heap, vm.array_proto);
    vm_push(vm, value_cell(&arr.head));
    for i32 i = 0; i < 3; i++ { js_array_set(arr, i, value_number(la[i])); }
    return vm_pop_ret(vm, value_cell(&arr.head));
}

private Value nat_os_parallelism(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return value_int(os_ncpu());
}

private Value nat_os_cpus(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 n = os_ncpu();
    JsObject* arr = js_new_array(&vm.heap, vm.array_proto);
    vm_push(vm, value_cell(&arr.head));
    for i32 i = 0; i < n; i++ {
        JsObject* cpu = js_new_object(&vm.heap, vm.object_proto);
        js_array_set(arr, i, value_cell(&cpu.head));
        def_value_enum(vm, cpu, "model", new_str(vm, "unknown"));
        def_value_enum(vm, cpu, "speed", value_number(0.0));
        JsObject* times = js_new_object(&vm.heap, vm.object_proto);
        def_value_enum(vm, cpu, "times", value_cell(&times.head));
        def_value_enum(vm, times, "user", value_number(0.0));
        def_value_enum(vm, times, "nice", value_number(0.0));
        def_value_enum(vm, times, "sys", value_number(0.0));
        def_value_enum(vm, times, "idle", value_number(0.0));
        def_value_enum(vm, times, "irq", value_number(0.0));
    }
    Value r = value_cell(&arr.head);
    vm_pop(vm);
    return r;
}
private Value nat_os_userinfo(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* o = js_new_object(&vm.heap, vm.object_proto);
    vm_push(vm, value_cell(&o.head));
    def_value_enum(vm, o, "username", os_cstr_or_empty(vm, os_user()));
    def_value_enum(vm, o, "homedir", os_cstr_or_empty(vm, os_home()));
    def_value_enum(vm, o, "uid", value_number(cast(f64, os_uid())));
    def_value_enum(vm, o, "gid", value_number(cast(f64, os_gid())));
    u8* sh = os_shell();
    def_value_enum(vm, o, "shell", sh == null ? value_null() : new_str(vm, str_from_cstr(sh)));
    Value r = value_cell(&o.head);
    vm_pop(vm);
    return r;
}

private JsObject* build_os_module(VM* vm) {
    JsObject* mod;
    JsObject* ns = new_node_module(vm, &mod);
    def_node_export(vm, mod, ns, "platform", &nat_os_platform);
    def_node_export(vm, mod, ns, "arch", &nat_os_arch);
    def_node_export(vm, mod, ns, "type", &nat_os_type);
    def_node_export(vm, mod, ns, "endianness", &nat_os_endianness);
    def_node_export(vm, mod, ns, "homedir", &nat_os_homedir);
    def_node_export(vm, mod, ns, "tmpdir", &nat_os_tmpdir);
    def_node_export(vm, mod, ns, "hostname", &nat_os_hostname);
    def_node_export(vm, mod, ns, "cpus", &nat_os_cpus);
    def_node_export(vm, mod, ns, "userInfo", &nat_os_userinfo);
    def_node_export(vm, mod, ns, "uptime", &nat_os_uptime);
    def_node_export(vm, mod, ns, "machine", &nat_os_machine);
    def_node_export(vm, mod, ns, "totalmem", &nat_os_totalmem);
    def_node_export(vm, mod, ns, "freemem", &nat_os_freemem);
    def_node_export(vm, mod, ns, "loadavg", &nat_os_loadavg);
    def_node_export(vm, mod, ns, "availableParallelism", &nat_os_parallelism);
    def_node_value(vm, mod, ns, "EOL", new_str(vm, os_eol_str()));
    def_node_value(vm, mod, ns, "devNull", new_str(vm, os_devnull_str()));
    return ns;
}

// --- events / EventEmitter --------------------------------------------------
//
// Per-instance state is a hidden `%events` object mapping each event name
// (string) to an ordered listener array. `once` listeners are stored as a
// self-removing wrapper native that carries the original in env2.

private bool ee_is_once_wrapper(Value v) {
    return value_is_native(v) && value_as_native(v).fun == &nat_ee_once_wrap;
}

// The original function behind a listener (a once-wrapper unwraps to its
// stored original; a plain listener is itself).
private Value ee_unwrap(Value v) {
    if ee_is_once_wrapper(v) { return value_as_native(v).env2; }
    return v;
}

private JsObject* ee_events(VM* vm, Value thisv, bool create) {
    if !value_is_object(thisv) { return null; }
    JsObject* self = value_as_object(thisv);
    Value ev;
    if js_get_prop(self, bi_atom(vm, "%events"), &ev) && value_is_object(ev) {
        return value_as_object(ev);
    }
    if !create { return null; }
    JsObject* e = js_new_object(&vm.heap, null);
    props_set_desc(&self.props, bi_atom(vm, "%events"), value_cell(&e.head), 0);
    return e;
}

// Listener lists hang off the hidden %events object, keyed by the event's
// property atom rather than its string form -- a Symbol names an event just as
// well as a string, and stringifying one throws.
private JsObject* ee_list(VM* vm, JsObject* events, u32 atom, bool create) {
    Value a;
    if js_get_prop(events, atom, &a) && value_is_array(a) { return value_as_object(a); }
    if !create { return null; }
    JsObject* arr = js_new_array(&vm.heap, vm.array_proto);
    props_set_desc(&events.props, atom, value_cell(&arr.head), PROP_DEFAULT);
    return arr;
}

// Removes the first listener that is `target` or a once-wrapper whose
// original is `target`; compacts in place. Returns true if one was removed.
private bool ee_remove_match(JsObject* list, Value target) {
    for i32 i = 0; i < list.elen; i++ {
        Value e = js_array_get(list, i);
        if value_same_bits(e, target) || value_same_bits(ee_unwrap(e), target) {
            for i32 j = i; j < list.elen - 1; j++ { js_array_set(list, j, js_array_get(list, j + 1)); }
            js_array_set_length(list, list.elen - 1);
            return true;
        }
    }
    return false;
}

// Adds `fn` to the listener array for arg[0]'s event; front-inserts when
// `prepend`. Shared by on/prependListener (and the once variants via `fn`
// being a wrapper).
// Fires 'newListener' / 'removeListener' on the emitter itself. Dispatched
// directly rather than through emit, so registering a meta listener does not
// recurse through the same path that is announcing it.
private void ee_emit_meta(VM* vm, Value thisv, str which, Value name, Value cb) {
    JsObject* events = ee_events(vm, thisv, false);
    if events == null { return; }
    JsObject* list = ee_list(vm, events, bi_atom(vm, which), false);
    if list == null || list.elen == 0 { return; }
    i32 n = list.elen;
    JsObject* snap = js_new_array(&vm.heap, vm.array_proto);
    vm_push(vm, value_cell(&snap.head));
    for i32 i = 0; i < n; i++ { js_array_set(snap, i, js_array_get(list, i)); }
    Value[2] a = { name, cb };
    for i32 i = 0; i < n; i++ {
        ignore vm_call_value(vm, js_array_get(snap, i), thisv, &a[0], 2);
        if vm.has_pending { break; }
    }
    vm_pop(vm);
}

private Value ee_add(VM* vm, Value thisv, Value* args, i32 argc, Value cb, bool prepend) {
    Value namev = arg_at(args, argc, 0);
    vm_push(vm, namev);
    vm_push(vm, cb);
    str sk;
    u32 natom = reflect_key(vm, namev, &sk);
    // announced before the listener is in place, as node does, so a handler
    // sees the count it is about to change
    ee_emit_meta(vm, thisv, "newListener", namev, cb);
    JsObject* events = ee_events(vm, thisv, true);
    JsObject* list = ee_list(vm, events, natom, true);
    if prepend {
        for i32 i = list.elen; i > 0; i-- { js_array_set(list, i, js_array_get(list, i - 1)); }
        js_array_set(list, 0, cb);
    } else {
        js_array_set(list, list.elen, cb);
    }
    vm_pop(vm);
    vm_pop(vm);
    return thisv;
}

private Value nat_ee_ctor(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    // state is lazy; `new` supplies the instance as thisv (returning a
    // non-reference keeps it — see OP_NEW). Nothing to initialize here.
    return value_undefined();
}

private Value nat_ee_on(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value cb = arg_at(args, argc, 1);
    if !value_is_callable(cb) {
        vm_throw_error(vm, ERR_TYPE, "listener must be a function");
        return value_undefined();
    }
    return ee_add(vm, thisv, args, argc, cb, false);
}

private Value nat_ee_prepend(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value cb = arg_at(args, argc, 1);
    if !value_is_callable(cb) {
        vm_throw_error(vm, ERR_TYPE, "listener must be a function");
        return value_undefined();
    }
    return ee_add(vm, thisv, args, argc, cb, true);
}

// Builds a once-wrapper native carrying (emitter, event name, original cb).
private Value ee_make_once(VM* vm, Value thisv, Value namev, Value cb) {
    vm_push(vm, namev);
    vm_push(vm, cb);
    JsNative* w = js_new_native(&vm.heap, &nat_ee_once_wrap, "");
    gc_barrier(&w.head, thisv);
    w.env0 = thisv;
    gc_barrier(&w.head, namev);
    w.env1 = namev;
    gc_barrier(&w.head, cb);
    w.env2 = cb;
    // rawListeners hands out the wrapper, so it carries the original for
    // callers that need to recognise it
    props_set_desc(&w.props, bi_atom(vm, "listener"), cb, PROP_DEFAULT);
    vm_pop(vm);
    vm_pop(vm);
    return value_cell(&w.head);
}

private Value nat_ee_once(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value cb = arg_at(args, argc, 1);
    if !value_is_callable(cb) {
        vm_throw_error(vm, ERR_TYPE, "listener must be a function");
        return value_undefined();
    }
    Value namev = arg_at(args, argc, 0);
    vm_push(vm, namev);
    Value w = ee_make_once(vm, thisv, namev, cb);
    vm_push(vm, w);
    Value r = ee_add(vm, thisv, args, argc, w, false);
    vm_pop(vm);
    vm_pop(vm);
    return r;
}

private Value nat_ee_prepend_once(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value cb = arg_at(args, argc, 1);
    if !value_is_callable(cb) {
        vm_throw_error(vm, ERR_TYPE, "listener must be a function");
        return value_undefined();
    }
    Value namev = arg_at(args, argc, 0);
    vm_push(vm, namev);
    Value w = ee_make_once(vm, thisv, namev, cb);
    vm_push(vm, w);
    Value r = ee_add(vm, thisv, args, argc, w, true);
    vm_pop(vm);
    vm_pop(vm);
    return r;
}

private Value nat_ee_once_wrap(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsNative* w = value_as_native(callee);
    Value emitter = w.env0;
    Value cb = w.env2;
    // detach this wrapper before firing (fires exactly once)
    JsObject* events = ee_events(vm, emitter, false);
    if events != null {
        str sk;
        JsObject* list = ee_list(vm, events, reflect_key(vm, w.env1, &sk), false);
        if list != null { ignore ee_remove_match(list, callee); }
    }
    return vm_call_value(vm, cb, thisv, args, argc);
}

private Value nat_ee_off(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value cb = arg_at(args, argc, 1);
    Value namev = arg_at(args, argc, 0);
    vm_push(vm, namev);
    JsObject* events = ee_events(vm, thisv, false);
    if events != null {
        str sk;
        JsObject* list = ee_list(vm, events, reflect_key(vm, namev, &sk), false);
        if list != null && ee_remove_match(list, cb) {
            ee_emit_meta(vm, thisv, "removeListener", namev, cb);
        }
    }
    vm_pop(vm);
    return thisv;
}

private Value nat_ee_emit(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value namev = arg_at(args, argc, 0);
    vm_push(vm, namev);
    str sk;
    u32 natom = reflect_key(vm, namev, &sk);
    JsObject* events = ee_events(vm, thisv, false);
    JsObject* list = events != null ? ee_list(vm, events, natom, false) : null;
    if list == null || list.elen == 0 {
        bool is_error = natom == bi_atom(vm, "error");
        vm_pop(vm);
        if is_error {
            Value errv = arg_at(args, argc, 1);
            if value_is_object(errv) { vm_throw(vm, errv); }
            else { vm_throw_error(vm, ERR_ERROR, "Unhandled 'error' event"); }
            return value_undefined();
        }
        return value_bool(false);
    }
    // snapshot: a listener (e.g. a once wrapper) may mutate the list
    i32 n = list.elen;
    JsObject* snap = js_new_array(&vm.heap, vm.array_proto);
    vm_push(vm, value_cell(&snap.head));
    for i32 i = 0; i < n; i++ { js_array_set(snap, i, js_array_get(list, i)); }
    i32 nargs = argc > 1 ? argc - 1 : 0;
    for i32 i = 0; i < n; i++ {
        Value lf = js_array_get(snap, i);
        ignore vm_call_value(vm, lf, thisv, args + 1, nargs);
        if vm.has_pending { break; }
    }
    vm_pop(vm);
    vm_pop(vm);
    return value_bool(true);
}

private Value nat_ee_listeners_impl(VM* vm, Value thisv, Value* args, i32 argc, bool raw) {
    Value namev = arg_at(args, argc, 0);
    vm_push(vm, namev);
    str sk;
    u32 natom = reflect_key(vm, namev, &sk);
    JsObject* out = js_new_array(&vm.heap, vm.array_proto);
    vm_push(vm, value_cell(&out.head));
    JsObject* events = ee_events(vm, thisv, false);
    JsObject* list = events != null ? ee_list(vm, events, natom, false) : null;
    if list != null {
        for i32 i = 0; i < list.elen; i++ {
            Value e = js_array_get(list, i);
            js_array_set(out, i, raw ? e : ee_unwrap(e));
        }
    }
    Value r = value_cell(&out.head);
    vm_pop(vm);
    vm_pop(vm);
    return r;
}

private Value nat_ee_listeners(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return nat_ee_listeners_impl(as_vm(vmp), thisv, args, argc, false);
}
private Value nat_ee_raw_listeners(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return nat_ee_listeners_impl(as_vm(vmp), thisv, args, argc, true);
}

private Value nat_ee_listener_count(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value namev = arg_at(args, argc, 0);
    vm_push(vm, namev);
    str sk;
    JsObject* events = ee_events(vm, thisv, false);
    JsObject* list = events != null
        ? ee_list(vm, events, reflect_key(vm, namev, &sk), false) : null;
    i32 c = list != null ? list.elen : 0;
    vm_pop(vm);
    return value_number(cast(f64, c));
}

private Value nat_ee_event_names(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* out = js_new_array(&vm.heap, vm.array_proto);
    vm_push(vm, value_cell(&out.head));
    JsObject* events = ee_events(vm, thisv, false);
    i32 n = 0;
    if events != null {
        // walked directly rather than through the own-keys helper, which
        // reports string keys only: a Symbol names an event too
        for i32 i = 0; i < events.props.len; i++ {
            Prop* pr = events.props.items + i;
            if !value_is_array(pr.val) { continue; }
            if value_as_object(pr.val).elen == 0 { continue; }
            js_array_set(out, n, atom_to_key(vm, pr.key));
            n++;
        }
    }
    Value r = value_cell(&out.head);
    vm_pop(vm);
    return r;
}

private Value nat_ee_remove_all(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* events = ee_events(vm, thisv, false);
    if events != null {
        Value namev = arg_at(args, argc, 0);
        if value_is_undefined(namev) {
            // clear everything: replace with a fresh %events
            JsObject* self = value_as_object(thisv);
            JsObject* fresh = js_new_object(&vm.heap, null);
            props_set_desc(&self.props, bi_atom(vm, "%events"), value_cell(&fresh.head), 0);
        } else {
            vm_push(vm, namev);
            str sk;
            JsObject* list = ee_list(vm, events, reflect_key(vm, namev, &sk), false);
            if list != null { js_array_set_length(list, 0); }
            vm_pop(vm);
        }
    }
    return thisv;
}

private Value nat_ee_set_max(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    if value_is_object(thisv) {
        js_set_prop(value_as_object(thisv), bi_atom(vm, "%maxListeners"),
            value_number(cast(f64, to_int_arg(arg_at(args, argc, 0)))));
    }
    return thisv;
}

private Value nat_ee_get_max(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    if value_is_object(thisv) {
        Value m;
        if js_get_prop(value_as_object(thisv), bi_atom(vm, "%maxListeners"), &m) && value_is_number(m) {
            return m;
        }
    }
    return value_number(10.0);
}

// Points `name` at the function already installed as `existing`.
private void ee_alias(VM* vm, JsObject* proto, str name, str existing) {
    Value v;
    if !js_get_prop(proto, bi_atom(vm, existing), &v) { return; }
    props_set_desc(&proto.props, bi_atom(vm, name), v, METHOD_ATTRS);
}

// EventEmitter.listenerCount(emitter, name): the pre-method spelling, still
// used by plenty of code.
private Value nat_ee_static_count(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    Value em = arg_at(args, argc, 0);
    if !value_is_object(em) { return value_number(0.0); }
    return nat_ee_listener_count(vmp, callee, em, args + 1, argc > 0 ? argc - 1 : 0);
}

private JsObject* build_events_module(VM* vm) {
    JsObject* proto = js_new_object(&vm.heap, vm.object_proto);
    vm_push(vm, value_cell(&proto.head));
    JsNative* ctor = js_new_native(&vm.heap, &nat_ee_ctor, "EventEmitter");
    vm_push(vm, value_cell(&ctor.head));
    props_set_desc(&ctor.props, vm.atom_prototype, value_cell(&proto.head), 0);
    link_ctor(vm, proto, ctor);

    // addListener and off are the same function object as on and
    // removeListener, not merely equivalent ones
    def_method(vm, proto, "on", &nat_ee_on);
    def_method(vm, proto, "once", &nat_ee_once);
    def_method(vm, proto, "removeListener", &nat_ee_off);
    ee_alias(vm, proto, "addListener", "on");
    ee_alias(vm, proto, "off", "removeListener");
    def_method(vm, proto, "emit", &nat_ee_emit);
    def_method(vm, proto, "removeAllListeners", &nat_ee_remove_all);
    def_method(vm, proto, "listeners", &nat_ee_listeners);
    def_method(vm, proto, "rawListeners", &nat_ee_raw_listeners);
    def_method(vm, proto, "listenerCount", &nat_ee_listener_count);
    def_method(vm, proto, "eventNames", &nat_ee_event_names);
    def_method(vm, proto, "prependListener", &nat_ee_prepend);
    def_method(vm, proto, "prependOnceListener", &nat_ee_prepend_once);
    def_method(vm, proto, "setMaxListeners", &nat_ee_set_max);
    def_method(vm, proto, "getMaxListeners", &nat_ee_get_max);

    props_set_desc(&ctor.props, bi_atom(vm, "EventEmitter"), value_cell(&ctor.head), PROP_DEFAULT);
    props_set_desc(&ctor.props, bi_atom(vm, "defaultMaxListeners"), value_number(10.0), PROP_DEFAULT);
    def_static(vm, ctor, "listenerCount", &nat_ee_static_count);

    // namespace: default = the EventEmitter class (require('events') is the
    // class in Node), plus a named EventEmitter export.
    JsObject* ns = js_new_object(&vm.heap, null);
    gc_root(&vm.heap, value_cell(&ns.head));
    props_set_desc(&ns.props, bi_atom(vm, "default"), value_cell(&ctor.head), PROP_DEFAULT);
    props_set_desc(&ns.props, bi_atom(vm, "EventEmitter"), value_cell(&ctor.head), PROP_DEFAULT);
    vm_pop(vm);
    vm_pop(vm);
    return ns;
}

// --- util -------------------------------------------------------------------

// promisify: the wrapper (env0 = original) builds a Promise and calls the
// original with a trailing (err, value) callback (env0 = the promise).
private Value nat_promisify_cb(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value p = value_as_native(callee).env0;
    Value err = arg_at(args, argc, 0);
    if !value_is_null(err) && !value_is_undefined(err) {
        vm_promise_settle(vm, p, err, true);
    } else {
        vm_promise_settle(vm, p, arg_at(args, argc, 1), false);
    }
    return value_undefined();
}

private Value nat_promisified(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value original = value_as_native(callee).env0;
    Value p = vm_promise_new(vm);
    vm_push(vm, p);
    JsNative* cb = js_new_native(&vm.heap, &nat_promisify_cb, "");
    gc_barrier(&cb.head, p);
    cb.env0 = p;
    Value cbv = value_cell(&cb.head);
    vm_push(vm, cbv);
    Value* callargs = alloc<Value>(argc + 1);
    for i32 i = 0; i < argc; i++ { *(callargs + i) = *(args + i); }
    *(callargs + argc) = cbv;
    ignore vm_call_value(vm, original, thisv, callargs, argc + 1);
    free(callargs);
    vm_pop(vm);
    vm_pop(vm);
    return p;
}

private Value nat_util_promisify(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value orig = arg_at(args, argc, 0);
    if !value_is_callable(orig) {
        vm_throw_error(vm, ERR_TYPE, "The \"original\" argument must be a function");
        return value_undefined();
    }
    vm_push(vm, orig);
    JsNative* w = js_new_native(&vm.heap, &nat_promisified, "");
    gc_barrier(&w.head, orig);
    w.env0 = orig;
    vm_pop(vm);
    return value_cell(&w.head);
}

// callbackify: on settle, invoke the trailing cb(err, value) as a
// microtask (via a resolved-promise reaction).
private Value nat_callbackify_ok(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value cbv = value_as_native(callee).env0;
    Value[2] ca;
    ca[0] = value_null();
    ca[1] = arg_at(args, argc, 0);
    ignore vm_call_value(vm, cbv, value_undefined(), &ca[0], 2);
    return value_undefined();
}
private Value nat_callbackify_err(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value cbv = value_as_native(callee).env0;
    Value[1] ca;
    ca[0] = arg_at(args, argc, 0);
    ignore vm_call_value(vm, cbv, value_undefined(), &ca[0], 1);
    return value_undefined();
}
private Value nat_callbackified(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value original = value_as_native(callee).env0;
    i32 nargs = argc > 0 ? argc - 1 : 0;
    Value cbv = arg_at(args, argc, nargs);   // last arg is the callback
    i32 rm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, cbv);
    Value p = vm_call_value(vm, original, thisv, args, nargs);
    gc_root(&vm.heap, p);
    if vm_is_promise(vm, p) {
        JsNative* onok = js_new_native(&vm.heap, &nat_callbackify_ok, "");
        gc_barrier(&onok.head, cbv);
        onok.env0 = cbv;
        gc_root(&vm.heap, value_cell(&onok.head));   // the next allocation would sweep it
        JsNative* onerr = js_new_native(&vm.heap, &nat_callbackify_err, "");
        gc_barrier(&onerr.head, cbv);
        onerr.env0 = cbv;
        ignore vm_promise_then(vm, p, value_cell(&onok.head), value_cell(&onerr.head));
    }
    gc_root_reset(&vm.heap, rm);
    return value_undefined();
}
private Value nat_util_callbackify(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value orig = arg_at(args, argc, 0);
    if !value_is_callable(orig) {
        vm_throw_error(vm, ERR_TYPE, "The \"original\" argument must be a function");
        return value_undefined();
    }
    vm_push(vm, orig);
    JsNative* w = js_new_native(&vm.heap, &nat_callbackified, "");
    gc_barrier(&w.head, orig);
    w.env0 = orig;
    vm_pop(vm);
    return value_cell(&w.head);
}

// inspect: the console string form; a top-level string is single-quoted
// (matching Node), unlike console.log.
// util.inspect quotes a top-level string, unlike console.log, which prints it
// as-is. Both use the same quoting so the delimiter choice cannot drift.
private Value util_inspect_value(VM* vm, Value v) {
    if value_is_string(v) { return vm_quoted_string(vm, sview(v)); }
    return js_console_string(vm, v);
}

private Value nat_util_inspect(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value v = arg_at(args, argc, 0);
    Value opts = arg_at(args, argc, 1);
    if value_is_object(opts) {
        Value d;
        if vm_get_prop_value(vm, opts, bi_atom(vm, "depth"), &d) && value_is_number(d) {
            if value_is_string(v) { return vm_quoted_string(vm, sview(v)); }
            return vm_inspect_depth(vm, v, to_int_arg(d));
        }
    }
    return util_inspect_value(vm, v);
}

// Appends the number-to-string of `x` (a JS number Value) to sb.
private void util_append_num(VM* vm, str_buf* sb, f64 x) {
    Value s = js_to_string_value(vm, value_number(x));
    str_buf_add(sb, sview(s));
}

private Value nat_util_format(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    str_buf out;
    str_buf_init(&out);
    i32 next = 1;
    Value fmtv = arg_at(args, argc, 0);
    // specifier processing only kicks in with a substitution argument; a
    // lone format string is returned verbatim (Node behavior).
    if argc >= 2 && value_is_string(fmtv) {
        str f = sview(fmtv);
        i32 i = 0;
        while i < f.len {
            u8 c = *(f.data + i);
            if c == '%' && i + 1 < f.len {
                u8 spec = *(f.data + i + 1);
                if spec == '%' { str_buf_add_byte(&out, cast(u8, '%')); i += 2; continue; }
                bool known = spec == 's' || spec == 'd' || spec == 'i' || spec == 'f'
                    || spec == 'j' || spec == 'o' || spec == 'O' || spec == 'c';
                if known {
                    if next >= argc {
                        str_buf_add_byte(&out, cast(u8, '%'));
                        str_buf_add_byte(&out, spec);
                    } else {
                        Value a = *(args + next);
                        next++;
                        i32 rm = gc_root_mark(&vm.heap);
                        gc_root(&vm.heap, a);
                        if spec == 's' {
                            Value s = js_console_string(vm, a);
                            str_buf_add(&out, sview(s));
                        } else if spec == 'd' || spec == 'f' {
                            util_append_num(vm, &out, js_to_number(a));
                        } else if spec == 'i' {
                            // parseInt, not Number: '12px' is 12 and '' is NaN
                            Value iv = nat_parseint(vmp, callee, thisv, args + next - 1, 1);
                            f64 n = js_to_number(iv);
                            if n != n { str_buf_add(&out, "NaN"); }
                            else { util_append_num(vm, &out, n); }
                        } else if spec == 'j' {
                            Value jr = nat_json_stringify(vmp, callee, thisv, args + next - 1, 1);
                            if vm.has_pending { vm.has_pending = false; vm.pending = value_undefined(); str_buf_add(&out, "[Circular]"); }
                            else if value_is_string(jr) { str_buf_add(&out, sview(jr)); }
                            else { str_buf_add(&out, "undefined"); }
                        } else if spec == 'c' {
                            // CSS directive: consume the arg, emit nothing
                        } else {
                            Value s = util_inspect_value(vm, a);   // %o / %O
                            str_buf_add(&out, sview(s));
                        }
                        gc_root_reset(&vm.heap, rm);
                    }
                    i += 2;
                    continue;
                }
            }
            str_buf_add_byte(&out, c);
            i++;
        }
    } else {
        next = 0;
    }
    // remaining args (space-joined, console.log-style)
    bool had_fmt = next > 0;
    for i32 k = next; k < argc; k++ {
        if had_fmt || out.len > 0 || k > next { str_buf_add_byte(&out, cast(u8, ' ')); }
        i32 rm = gc_root_mark(&vm.heap);
        Value s = js_console_string(vm, *(args + k));
        gc_root(&vm.heap, s);
        str_buf_add(&out, sview(s));
        gc_root_reset(&vm.heap, rm);
    }
    Value r = new_str(vm, str_buf_to_str(&out));
    str_buf_free(&out);
    return r;
}

private Value nat_util_inherits(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value ctor = arg_at(args, argc, 0);
    Value superc = arg_at(args, argc, 1);
    if !value_is_callable(ctor) || !value_is_callable(superc) {
        vm_throw_error(vm, ERR_TYPE, "inherits expects two constructors");
        return value_undefined();
    }
    // super proto
    Value sp;
    JsObject* super_proto = null;
    if vm_get_prop_value(vm, superc, vm.atom_prototype, &sp) && value_is_object(sp) {
        super_proto = value_as_object(sp);
    }
    JsObject* newproto = js_new_object(&vm.heap, super_proto);
    vm_push(vm, value_cell(&newproto.head));
    props_set_desc(&newproto.props, atom_intern(&vm.atoms, "constructor"), ctor, METHOD_ATTRS);
    // set ctor.prototype = newproto, ctor.super_ = superc
    if value_is_native(ctor) {
        props_set_desc(&value_as_native(ctor).props, vm.atom_prototype, value_cell(&newproto.head), PROP_WRITABLE);
        props_set_desc(&value_as_native(ctor).props, atom_intern(&vm.atoms, "super_"), superc, PROP_DEFAULT);
    } else if value_is_function(ctor) {
        props_set_desc(&value_as_function(ctor).props, vm.atom_prototype, value_cell(&newproto.head), PROP_WRITABLE);
        props_set_desc(&value_as_function(ctor).props, atom_intern(&vm.atoms, "super_"), superc, PROP_DEFAULT);
    }
    vm_pop(vm);
    return value_undefined();
}

// deprecate: passthrough wrapper (env0 = original fn). No warning emitted.
private Value nat_deprecated_call(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    return vm_call_value(vm, value_as_native(callee).env0, thisv, args, argc);
}
private Value nat_util_deprecate(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value orig = arg_at(args, argc, 0);
    if !value_is_callable(orig) { return orig; }
    vm_push(vm, orig);
    JsNative* w = js_new_native(&vm.heap, &nat_deprecated_call, "deprecated");
    gc_barrier(&w.head, orig);
    w.env0 = orig;
    vm_pop(vm);
    return value_cell(&w.head);
}

// --- util.isDeepStrictEqual ---

private bool proto_chain_has(Value v, JsObject* target) {
    if !value_is_object(v) && !value_is_array(v) { return false; }
    JsObject* cur = value_as_object(v).proto;
    while cur != null {
        if cur == target { return true; }
        cur = cur.proto;
    }
    return false;
}

// Structural equality, as assert.deepStrictEqual and util.isDeepStrictEqual
// define it. `seen` holds the pairs currently being compared, so a pair of
// structures that refer to themselves the same way compares equal instead of
// recursing until the depth guard gives up and calls them different.
private bool deep_equal_seen(VM* vm, Value a, Value b, i32 depth, Vec<u64>* seen) {
    if depth > 200 { return false; }
    if js_same_value(a, b) { return true; }

    // a pair already under comparison is taken as equal: the question is
    // whether assuming so leads to a contradiction elsewhere, and nothing here
    // has found one
    if value_is_cell(a) && value_is_cell(b) {
        for i32 i = 0; i + 1 < seen.len; i += 2 {
            if vec_get(seen, i) == a.bits && vec_get(seen, i + 1) == b.bits { return true; }
        }
    }

    // both dates: compare time value
    if proto_chain_has(a, vm.date_proto) && proto_chain_has(b, vm.date_proto) {
        Value ta;
        Value tb;
        u32 tatom = atom_intern(&vm.atoms, "%t");
        bool ha = js_get_prop(value_as_object(a), tatom, &ta);
        bool hb = js_get_prop(value_as_object(b), tatom, &tb);
        if ha && hb { return js_to_number(ta) == js_to_number(tb); }
    }

    // regular expressions carry their meaning in source and flags, neither of
    // which is an enumerable property, so the walk below would call any two
    // of them equal
    bool are = proto_chain_has(a, vm.regexp_proto);
    bool bre = proto_chain_has(b, vm.regexp_proto);
    if are || bre {
        if !are || !bre { return false; }
        Value asrc;
        Value bsrc;
        Value afl;
        Value bfl;
        ignore vm_get_prop_value(vm, a, bi_atom(vm, "source"), &asrc);
        ignore vm_get_prop_value(vm, b, bi_atom(vm, "source"), &bsrc);
        ignore vm_get_prop_value(vm, a, bi_atom(vm, "flags"), &afl);
        ignore vm_get_prop_value(vm, b, bi_atom(vm, "flags"), &bfl);
        return js_same_value(asrc, bsrc) && js_same_value(afl, bfl);
    }

    // Maps and Sets compare by contents, not identity: their entries live in
    // their own storage, so the property walk below would call any two of them
    // equal
    JsMap* ma = map_storage(vm, a);
    JsMap* mb = map_storage(vm, b);
    if (ma != null) != (mb != null) { return false; }
    if ma != null {
        if ma.is_set != mb.is_set { return false; }
        if ma.count != mb.count { return false; }
        for i32 i = 0; i < ma.len; i++ {
            if !ma.live[i] { continue; }
            i32 j = map_find(mb, ma.keys[i]);
            if j < 0 { return false; }
            if !ma.is_set && !deep_equal_seen(vm, ma.vals[i], mb.vals[j], depth + 1, seen) {
                return false;
            }
        }
        return true;
    }

    // A typed array's elements are bytes in a buffer, not properties. Same
    // view type (hence same prototype), same length, same contents.
    bool ata = vm_is_typed_array(a);
    bool bta = vm_is_typed_array(b);
    if ata || bta {
        if !ata || !bta { return false; }
        JsObject* ao = value_as_object(a);
        JsObject* bo = value_as_object(b);
        if ao.proto != bo.proto { return false; }
        i32 alen = ta_len(vm, ao);
        if alen != ta_len(vm, bo) { return false; }
        for i32 i = 0; i < alen; i++ {
            if !js_same_value(vm_ta_get(vm, ao, i), vm_ta_get(vm, bo, i)) { return false; }
        }
        return true;
    }

    bool aarr = value_is_array(a);
    bool barr = value_is_array(b);
    if aarr != barr { return false; }
    if value_is_object(a) && value_is_object(b) {
        // strict deep equality includes the prototype: two classes with the
        // same fields are still two different types
        if value_as_object(a).proto != value_as_object(b).proto { return false; }
    }
    if value_is_cell(a) && value_is_cell(b) {
        vec_push(seen, a.bits);
        vec_push(seen, b.bits);
    }
    bool result = false;
    if aarr {
        JsObject* ao = value_as_object(a);
        JsObject* bo = value_as_object(b);
        result = ao.elen == bo.elen;
        for i32 i = 0; result && i < ao.elen; i++ {
            if !deep_equal_seen(vm, js_array_get(ao, i), js_array_get(bo, i), depth + 1, seen) {
                result = false;
            }
        }
    } else if value_is_object(a) && value_is_object(b) {
        i32 rm = gc_root_mark(&vm.heap);
        JsObject* ak = vm_own_keys(vm, a);
        gc_root(&vm.heap, value_cell(&ak.head));
        JsObject* bk = vm_own_keys(vm, b);
        gc_root(&vm.heap, value_cell(&bk.head));
        bool eq = ak.elen == bk.elen;
        for i32 i = 0; eq && i < ak.elen; i++ {
            Value kv = js_array_get(ak, i);
            u32 katom = atom_intern(&vm.atoms, sview(kv));
            Value av;
            Value bv;
            bool hb = js_get_prop(value_as_object(b), katom, &bv);
            bool ha = js_get_prop(value_as_object(a), katom, &av);
            if !ha || !hb || !deep_equal_seen(vm, av, bv, depth + 1, seen) { eq = false; }
        }
        gc_root_reset(&vm.heap, rm);
        result = eq;
    }
    if value_is_cell(a) && value_is_cell(b) {
        seen.len = seen.len - 2;
    }
    return result;
}

private bool deep_equal(VM* vm, Value a, Value b, i32 depth) {
    Vec<u64> seen = vec_new<u64>(8);
    bool r = deep_equal_seen(vm, a, b, depth, &seen);
    vec_free(&seen);
    return r;
}

private Value nat_util_deep_equal(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    return value_bool(deep_equal(vm, arg_at(args, argc, 0), arg_at(args, argc, 1), 0));
}

// --- util.types ---

private Value nat_types_is_date(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return value_bool(proto_chain_has(arg_at(args, argc, 0), as_vm(vmp).date_proto));
}
private Value nat_types_is_regexp(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return value_bool(proto_chain_has(arg_at(args, argc, 0), as_vm(vmp).regexp_proto));
}
private Value nat_types_is_typedarray(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return value_bool(vm_is_typed_array(arg_at(args, argc, 0)));
}
private Value nat_types_is_arraybuffer(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return value_bool(is_arraybuffer(as_vm(vmp), arg_at(args, argc, 0)));
}
private Value nat_types_is_map(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    JsMap* mp = map_storage(as_vm(vmp), arg_at(args, argc, 0));
    return value_bool(mp != null && !mp.is_set);
}
private Value nat_types_is_set(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    JsMap* mp = map_storage(as_vm(vmp), arg_at(args, argc, 0));
    return value_bool(mp != null && mp.is_set);
}
private Value nat_types_is_promise(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return value_bool(vm_is_promise(as_vm(vmp), arg_at(args, argc, 0)));
}
private Value nat_types_is_native_error(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return value_bool(proto_chain_has(arg_at(args, argc, 0), as_vm(vmp).error_protos[ERR_ERROR]));
}
private Value nat_types_is_async_fn(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    Value v = arg_at(args, argc, 0);
    return value_bool(value_is_function(v) && value_as_function(v).tmpl != null && value_as_function(v).tmpl.is_async);
}
private Value nat_types_is_gen_fn(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    Value v = arg_at(args, argc, 0);
    return value_bool(value_is_function(v) && value_as_function(v).tmpl != null && value_as_function(v).tmpl.is_gen);
}
private Value nat_types_false(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return value_bool(false);
}

private Value util_global(VM* vm, str name) {
    Value* g = intmap_get<Value>(&vm.globals, bi_atom(vm, name));
    if g != null { return *g; }
    return value_undefined();
}

private JsObject* build_util_module(VM* vm) {
    JsObject* mod;
    JsObject* ns = new_node_module(vm, &mod);
    def_node_export(vm, mod, ns, "promisify", &nat_util_promisify);
    def_node_export(vm, mod, ns, "callbackify", &nat_util_callbackify);
    def_node_export(vm, mod, ns, "format", &nat_util_format);
    def_node_export(vm, mod, ns, "stripVTControlCharacters", &nat_util_strip_vt);
    def_node_export(vm, mod, ns, "toUSVString", &nat_util_tousv);
    def_node_export(vm, mod, ns, "debuglog", &nat_util_debuglog);
    def_node_export(vm, mod, ns, "debug", &nat_util_debuglog);
    def_node_export(vm, mod, ns, "inspect", &nat_util_inspect);
    // util.inspect.custom: the registered symbol a type uses to say how it
    // should print. Libraries test for it, so its absence is visible even
    // where nothing here consults it yet.
    Value insp;
    if js_get_prop(mod, bi_atom(vm, "inspect"), &insp) && value_is_native(insp) {
        Value kname = new_str(vm, "nodejs.util.inspect.custom");
        vm_push(vm, kname);
        Value[1] ka = { kname };
        Value sym = nat_symbol_for(cast(void*, vm), value_undefined(), value_undefined(), &ka[0], 1);
        vm_pop(vm);
        props_set_desc(&value_as_native(insp).props, bi_atom(vm, "custom"), sym, 0);
        vm.util_inspect_fn = insp;
    }
    def_node_export(vm, mod, ns, "inherits", &nat_util_inherits);
    def_node_export(vm, mod, ns, "deprecate", &nat_util_deprecate);
    def_node_export(vm, mod, ns, "isDeepStrictEqual", &nat_util_deep_equal);
    def_node_value(vm, mod, ns, "TextEncoder", util_global(vm, "TextEncoder"));
    def_node_value(vm, mod, ns, "TextDecoder", util_global(vm, "TextDecoder"));

    // util.types
    JsObject* types = js_new_object(&vm.heap, vm.object_proto);
    def_node_value(vm, mod, ns, "types", value_cell(&types.head));
    def_method(vm, types, "isDate", &nat_types_is_date);
    def_method(vm, types, "isRegExp", &nat_types_is_regexp);
    def_method(vm, types, "isMap", &nat_types_is_map);
    def_method(vm, types, "isSet", &nat_types_is_set);
    def_method(vm, types, "isPromise", &nat_types_is_promise);
    def_method(vm, types, "isNativeError", &nat_types_is_native_error);
    def_method(vm, types, "isTypedArray", &nat_types_is_typedarray);
    def_method(vm, types, "isArrayBuffer", &nat_types_is_arraybuffer);
    def_method(vm, types, "isAsyncFunction", &nat_types_is_async_fn);
    def_method(vm, types, "isGeneratorFunction", &nat_types_is_gen_fn);
    // isProxy stays a stub: a Proxy is transparent here, and answering true
    // would claim a distinction nothing else can observe
    def_method(vm, types, "isProxy", &nat_types_false);
    return ns;
}

// --- crypto -----------------------------------------------------------------
//
// SHA-256 (FIPS 180-4) plus a platform CSPRNG for randomBytes / randomUUID.

private u32 sha_rotr(u32 x, u32 n) { return (x >> n) | (x << (32 - n)); }

private void sha256_block(u8* block, u32* state, u32* k) {
    when arch(x64) || arch(arm64) {
        if sha256_hw_on() {
            sha256_compress(state, block, 1);
            return;
        }
    }
    noinit u32[64] w;
    for i32 i = 0; i < 16; i++ {
        i32 off = i * 4;
        u32 b0 = cast(u32, *(block + off));
        u32 b1 = cast(u32, *(block + off + 1));
        u32 b2 = cast(u32, *(block + off + 2));
        u32 b3 = cast(u32, *(block + off + 3));
        w[i] = (b0 << 24) | (b1 << 16) | (b2 << 8) | b3;
    }
    for i32 i = 16; i < 64; i++ {
        u32 w15 = w[i - 15];
        u32 w2 = w[i - 2];
        u32 s0 = sha_rotr(w15, 7) ^ sha_rotr(w15, 18) ^ (w15 >> 3);
        u32 s1 = sha_rotr(w2, 17) ^ sha_rotr(w2, 19) ^ (w2 >> 10);
        w[i] = w[i - 16] + s0 + w[i - 7] + s1;
    }
    // working variables in a small memory-backed array
    u32[8] v;
    for i32 i = 0; i < 8; i++ { v[i] = *(state + i); }
    for i32 i = 0; i < 64; i++ {
        u32 e = v[4];
        u32 S1 = sha_rotr(e, 6) ^ sha_rotr(e, 11) ^ sha_rotr(e, 25);
        u32 ch = v[6] ^ (e & (v[5] ^ v[6]));
        u32 t1 = v[7] + S1 + ch + *(k + i) + w[i];
        u32 a = v[0];
        u32 S0 = sha_rotr(a, 2) ^ sha_rotr(a, 13) ^ sha_rotr(a, 22);
        u32 maj = (a & v[1]) ^ (a & v[2]) ^ (v[1] & v[2]);
        u32 t2 = S0 + maj;
        v[7] = v[6]; v[6] = v[5]; v[5] = v[4]; v[4] = v[3] + t1;
        v[3] = v[2]; v[2] = v[1]; v[1] = v[0]; v[0] = t1 + t2;
    }
    for i32 i = 0; i < 8; i++ { *(state + i) = *(state + i) + v[i]; }
}

// Hashes `len` bytes at `data` into 32 output bytes.
private void sha256_hash(u8* data, i32 len, u8* out) {
    u32[64] k = {
        0x428A2F98, 0x71374491, 0xB5C0FBCF, 0xE9B5DBA5, 0x3956C25B, 0x59F111F1, 0x923F82A4, 0xAB1C5ED5,
        0xD807AA98, 0x12835B01, 0x243185BE, 0x550C7DC3, 0x72BE5D74, 0x80DEB1FE, 0x9BDC06A7, 0xC19BF174,
        0xE49B69C1, 0xEFBE4786, 0x0FC19DC6, 0x240CA1CC, 0x2DE92C6F, 0x4A7484AA, 0x5CB0A9DC, 0x76F988DA,
        0x983E5152, 0xA831C66D, 0xB00327C8, 0xBF597FC7, 0xC6E00BF3, 0xD5A79147, 0x06CA6351, 0x14292967,
        0x27B70A85, 0x2E1B2138, 0x4D2C6DFC, 0x53380D13, 0x650A7354, 0x766A0ABB, 0x81C2C92E, 0x92722C85,
        0xA2BFE8A1, 0xA81A664B, 0xC24B8B70, 0xC76C51A3, 0xD192E819, 0xD6990624, 0xF40E3585, 0x106AA070,
        0x19A4C116, 0x1E376C08, 0x2748774C, 0x34B0BCB5, 0x391C0CB3, 0x4ED8AA4A, 0x5B9CCA4F, 0x682E6FF3,
        0x748F82EE, 0x78A5636F, 0x84C87814, 0x8CC70208, 0x90BEFFFA, 0xA4506CEB, 0xBEF9A3F7, 0xC67178F2
    };
    u32[8] state = {
        0x6A09E667, 0xBB67AE85, 0x3C6EF372, 0xA54FF53A, 0x510E527F, 0x9B05688C, 0x1F83D9AB, 0x5BE0CD19
    };
    i32 pos = 0;
    when arch(x64) || arch(arm64) {
        if sha256_hw_on() && len >= 64 {
            pos = (len / 64) * 64;
            sha256_compress(&state[0], data, cast(i64, len / 64));
        }
    }
    while pos + 64 <= len {
        sha256_block(data + pos, &state[0], &k[0]);
        pos = pos + 64;
    }
    u8[128] final_buf;
    memset(cast(void*, &final_buf[0]), 0, 128);
    i32 remaining = len - pos;
    if remaining > 0 { memcpy(cast(void*, &final_buf[0]), cast(void*, data + pos), cast(i64, remaining)); }
    final_buf[remaining] = 0x80;
    if remaining >= 56 {
        sha256_block(&final_buf[0], &state[0], &k[0]);
        memset(cast(void*, &final_buf[0]), 0, 64);
    }
    i64 bitlen = cast(i64, len) * 8;
    final_buf[56] = cast(u8, bitlen >> 56);
    final_buf[57] = cast(u8, (bitlen >> 48) & 0xFF);
    final_buf[58] = cast(u8, (bitlen >> 40) & 0xFF);
    final_buf[59] = cast(u8, (bitlen >> 32) & 0xFF);
    final_buf[60] = cast(u8, (bitlen >> 24) & 0xFF);
    final_buf[61] = cast(u8, (bitlen >> 16) & 0xFF);
    final_buf[62] = cast(u8, (bitlen >> 8) & 0xFF);
    final_buf[63] = cast(u8, bitlen & 0xFF);
    sha256_block(&final_buf[0], &state[0], &k[0]);
    for i32 i = 0; i < 8; i++ {
        u32 v = state[i];
        *(out + i * 4) = cast(u8, v >> 24);
        *(out + i * 4 + 1) = cast(u8, (v >> 16) & 0xFF);
        *(out + i * 4 + 2) = cast(u8, (v >> 8) & 0xFF);
        *(out + i * 4 + 3) = cast(u8, v & 0xFF);
    }
}

// MD5 (RFC 1321). Legacy, but createHash('md5') is common; cifra ships no MD5.

private u32 md5_lrot(u32 x, u32 c) { return (x << c) | (x >> (32 - c)); }

private void md5_block(u8* block, u32* st, u32* kt, u8* sh) {
    u32[16] m;
    for i32 i = 0; i < 16; i++ {
        i32 off = i * 4;
        u32 b0 = cast(u32, *(block + off));
        u32 b1 = cast(u32, *(block + off + 1));
        u32 b2 = cast(u32, *(block + off + 2));
        u32 b3 = cast(u32, *(block + off + 3));
        m[i] = b0 | (b1 << 8) | (b2 << 16) | (b3 << 24);   // little-endian
    }
    u32 a = *(st + 0);
    u32 b = *(st + 1);
    u32 c = *(st + 2);
    u32 d = *(st + 3);
    for i32 i = 0; i < 64; i++ {
        u32 f;
        i32 g;
        if i < 16 { f = (b & c) | ((~b) & d); g = i; }
        else if i < 32 { f = (d & b) | ((~d) & c); g = (5 * i + 1) & 15; }
        else if i < 48 { f = b ^ c ^ d; g = (3 * i + 5) & 15; }
        else { f = c ^ (b | (~d)); g = (7 * i) & 15; }
        f = f + a + *(kt + i) + m[g];
        a = d; d = c; c = b;
        b = b + md5_lrot(f, cast(u32, *(sh + i)));
    }
    *(st + 0) = *(st + 0) + a;
    *(st + 1) = *(st + 1) + b;
    *(st + 2) = *(st + 2) + c;
    *(st + 3) = *(st + 3) + d;
}

private void md5_hash(u8* data, i32 len, u8* out) {
    u32[64] kt = {
        0xD76AA478, 0xE8C7B756, 0x242070DB, 0xC1BDCEEE, 0xF57C0FAF, 0x4787C62A, 0xA8304613, 0xFD469501,
        0x698098D8, 0x8B44F7AF, 0xFFFF5BB1, 0x895CD7BE, 0x6B901122, 0xFD987193, 0xA679438E, 0x49B40821,
        0xF61E2562, 0xC040B340, 0x265E5A51, 0xE9B6C7AA, 0xD62F105D, 0x02441453, 0xD8A1E681, 0xE7D3FBC8,
        0x21E1CDE6, 0xC33707D6, 0xF4D50D87, 0x455A14ED, 0xA9E3E905, 0xFCEFA3F8, 0x676F02D9, 0x8D2A4C8A,
        0xFFFA3942, 0x8771F681, 0x6D9D6122, 0xFDE5380C, 0xA4BEEA44, 0x4BDECFA9, 0xF6BB4B60, 0xBEBFBC70,
        0x289B7EC6, 0xEAA127FA, 0xD4EF3085, 0x04881D05, 0xD9D4D039, 0xE6DB99E5, 0x1FA27CF8, 0xC4AC5665,
        0xF4292244, 0x432AFF97, 0xAB9423A7, 0xFC93A039, 0x655B59C3, 0x8F0CCC92, 0xFFEFF47D, 0x85845DD1,
        0x6FA87E4F, 0xFE2CE6E0, 0xA3014314, 0x4E0811A1, 0xF7537E82, 0xBD3AF235, 0x2AD7D2BB, 0xEB86D391
    };
    u8[64] sh = {
        7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22,
        5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20,
        4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23,
        6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21
    };
    u32[4] st = { 0x67452301, 0xEFCDAB89, 0x98BADCFE, 0x10325476 };
    i32 pos = 0;
    while pos + 64 <= len {
        md5_block(data + pos, &st[0], &kt[0], &sh[0]);
        pos = pos + 64;
    }
    u8[128] fb;
    memset(cast(void*, &fb[0]), 0, 128);
    i32 rem = len - pos;
    if rem > 0 { memcpy(cast(void*, &fb[0]), cast(void*, data + pos), cast(i64, rem)); }
    fb[rem] = 0x80;
    i32 nb = rem >= 56 ? 128 : 64;
    i64 bitlen = cast(i64, len) * 8;
    for i32 i = 0; i < 8; i++ { fb[nb - 8 + i] = cast(u8, (bitlen >> (i * 8)) & 0xFF); }   // little-endian length
    md5_block(&fb[0], &st[0], &kt[0], &sh[0]);
    if nb == 128 { md5_block(&fb[64], &st[0], &kt[0], &sh[0]); }
    for i32 i = 0; i < 4; i++ {
        u32 v = st[i];
        *(out + i * 4) = cast(u8, v & 0xFF);
        *(out + i * 4 + 1) = cast(u8, (v >> 8) & 0xFF);
        *(out + i * 4 + 2) = cast(u8, (v >> 16) & 0xFF);
        *(out + i * 4 + 3) = cast(u8, (v >> 24) & 0xFF);
    }
}

// SHA-1 (FIPS 180-4). Legacy, but createHash('sha1') is common; cifra ships no SHA-1.

private u32 sha1_lrot(u32 x, u32 n) { return (x << n) | (x >> (32 - n)); }

private void sha1_block(u8* block, u32* h) {
    noinit u32[80] w;
    for i32 i = 0; i < 16; i++ {
        i32 off = i * 4;
        u32 b0 = cast(u32, *(block + off));
        u32 b1 = cast(u32, *(block + off + 1));
        u32 b2 = cast(u32, *(block + off + 2));
        u32 b3 = cast(u32, *(block + off + 3));
        w[i] = (b0 << 24) | (b1 << 16) | (b2 << 8) | b3;
    }
    for i32 i = 16; i < 80; i++ {
        u32 v = w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16];
        w[i] = sha1_lrot(v, 1);
    }
    u32 a = *(h + 0);
    u32 b = *(h + 1);
    u32 c = *(h + 2);
    u32 d = *(h + 3);
    u32 e = *(h + 4);
    for i32 i = 0; i < 80; i++ {
        u32 f;
        u32 k;
        if i < 20 { f = (b & c) | ((~b) & d); k = 0x5A827999; }
        else if i < 40 { f = b ^ c ^ d; k = 0x6ED9EBA1; }
        else if i < 60 { f = (b & c) | (b & d) | (c & d); k = 0x8F1BBCDC; }
        else { f = b ^ c ^ d; k = 0xCA62C1D6; }
        u32 t = sha1_lrot(a, 5) + f + e + k + w[i];
        e = d; d = c; c = sha1_lrot(b, 30); b = a; a = t;
    }
    *(h + 0) = *(h + 0) + a;
    *(h + 1) = *(h + 1) + b;
    *(h + 2) = *(h + 2) + c;
    *(h + 3) = *(h + 3) + d;
    *(h + 4) = *(h + 4) + e;
}

private void sha1_hash(u8* data, i32 len, u8* out) {
    u32[5] h = { 0x67452301, 0xEFCDAB89, 0x98BADCFE, 0x10325476, 0xC3D2E1F0 };
    i32 pos = 0;
    while pos + 64 <= len {
        sha1_block(data + pos, &h[0]);
        pos = pos + 64;
    }
    u8[128] fb;
    memset(cast(void*, &fb[0]), 0, 128);
    i32 rem = len - pos;
    if rem > 0 { memcpy(cast(void*, &fb[0]), cast(void*, data + pos), cast(i64, rem)); }
    fb[rem] = 0x80;
    i32 nb = rem >= 56 ? 128 : 64;
    i64 bitlen = cast(i64, len) * 8;
    for i32 i = 0; i < 8; i++ { fb[nb - 1 - i] = cast(u8, (bitlen >> (i * 8)) & 0xFF); }   // big-endian length
    sha1_block(&fb[0], &h[0]);
    if nb == 128 { sha1_block(&fb[64], &h[0]); }
    for i32 i = 0; i < 5; i++ {
        u32 v = h[i];
        *(out + i * 4) = cast(u8, v >> 24);
        *(out + i * 4 + 1) = cast(u8, (v >> 16) & 0xFF);
        *(out + i * 4 + 2) = cast(u8, (v >> 8) & 0xFF);
        *(out + i * 4 + 3) = cast(u8, v & 0xFF);
    }
}

// Digest algorithms are keyed by their output length, which is unique across
// the supported set: md5=16, sha1=20, sha256=32, sha384=48, sha512=64.
// Returns the length, or -1 for an unsupported name.
private i32 crypto_algo_id(str a) {
    if ci_eq(a, "md5") { return 16; }
    if ci_eq(a, "sha1") || ci_eq(a, "sha-1") { return 20; }
    if ci_eq(a, "sha224") || ci_eq(a, "sha-224") { return 28; }
    if ci_eq(a, "sha256") || ci_eq(a, "sha-256") { return 32; }
    if ci_eq(a, "sha384") || ci_eq(a, "sha-384") { return 48; }
    if ci_eq(a, "sha512") || ci_eq(a, "sha-512") { return 64; }
    return 0 - 1;
}

// HMAC block size: 64 for md5/sha1/sha256, 128 for sha384/sha512.
private i32 crypto_algo_block_len(i32 dlen) { return dlen <= 32 ? 64 : 128; }

// One-shot hash of `len` bytes at `data` into `dlen` output bytes.
private void crypto_algo_hash(i32 dlen, u8* data, i32 len, u8* out) {
    if dlen == 16 { md5_hash(data, len, out); }
    else if dlen == 20 { sha1_hash(data, len, out); }
    else if dlen == 28 {
        // SHA-224 is SHA-256 with a different start state, truncated
        cf_sha256_context st;
        cf_sha224_init(&st);
        cf_sha224_update(&st, cast(void*, data), cast(u64, len));
        cf_sha224_digest_final(&st, out);
    }
    else if dlen == 32 { sha256_hash(data, len, out); }
    else if dlen == 48 {
        cf_sha512_context st;
        cf_sha384_init(&st);
        cf_sha384_update(&st, cast(void*, data), cast(u64, len));
        cf_sha384_digest_final(&st, out);
    } else {
        cf_sha512_context st;
        cf_sha512_init(&st);
        cf_sha512_update(&st, cast(void*, data), cast(u64, len));
        cf_sha512_digest_final(&st, out);
    }
}

// HMAC (RFC 2104): H((K0^opad) || H((K0^ipad) || msg)), where K0 is the key
// hashed down if it exceeds the block, else zero-padded to the block.
private void hmac_compute(i32 dlen, u8* key, i32 klen, u8* msg, i32 mlen, u8* out) {
    i32 bs = crypto_algo_block_len(dlen);
    u8* k0 = alloc<u8>(bs);
    memset(cast(void*, k0), 0, cast(i64, bs));
    if klen > bs {
        crypto_algo_hash(dlen, key, klen, k0);   // rest of k0 stays zero
    } else if klen > 0 {
        memcpy(cast(void*, k0), cast(void*, key), cast(i64, klen));
    }
    i32 inner_len = bs + mlen;
    u8* inner = alloc<u8>(inner_len > 0 ? inner_len : 1);
    for i32 i = 0; i < bs; i++ { *(inner + i) = *(k0 + i) ^ 0x36; }
    if mlen > 0 { memcpy(cast(void*, inner + bs), cast(void*, msg), cast(i64, mlen)); }
    u8[64] ihash;
    crypto_algo_hash(dlen, inner, inner_len, &ihash[0]);
    i32 outer_len = bs + dlen;
    u8* outer = alloc<u8>(outer_len);
    for i32 i = 0; i < bs; i++ { *(outer + i) = *(k0 + i) ^ 0x5C; }
    memcpy(cast(void*, outer + bs), cast(void*, &ihash[0]), cast(i64, dlen));
    crypto_algo_hash(dlen, outer, outer_len, out);
    free(k0);
    free(inner);
    free(outer);
}

// Platform CSPRNG: fills `n` bytes at `buf`. Returns false if unavailable.
when os(windows) {
    private extern "advapi32.dll" u8 SystemFunction036(void* buf, u32 len);
    private bool os_random(u8* buf, i32 n) { return SystemFunction036(cast(void*, buf), cast(u32, n)) != 0; }
}
else when os(macos) || os(ios) {
    private extern "libSystem.B.dylib" void arc4random_buf(void* buf, u64 n);
    private bool os_random(u8* buf, i32 n) { arc4random_buf(cast(void*, buf), cast(u64, n)); return true; }
}
else when os(linux) {
    private extern "libc.so.6" i64 getrandom(void* buf, u64 len, u32 flags);
    private bool os_random(u8* buf, i32 n) {
        i32 got = 0;
        while got < n {
            i64 r = getrandom(cast(void*, buf + got), cast(u64, n - got), 0);
            if r <= 0 { return got > 0; }
            got += cast(i32, r);
        }
        return true;
    }
}
else when os(android) {
    private extern "libc.so" i64 getrandom(void* buf, u64 len, u32 flags);
    private bool os_random(u8* buf, i32 n) {
        i32 got = 0;
        while got < n {
            i64 r = getrandom(cast(void*, buf + got), cast(u64, n - got), 0);
            if r <= 0 { return got > 0; }
            got += cast(i32, r);
        }
        return true;
    }
}
else when os(wasm) {
    // Entropy comes from the host's CSPRNG. When it reports failure the
    // crypto functions throw rather than fall back to a weaker source.
    private bool os_random(u8* buf, i32 n) { return host_random_bytes(buf, n) != 0; }
}
else when os(uefi) {
    // Entropy comes from whatever the embedder attached to the machine's
    // source. When there is none, or it reports failure, the crypto
    // functions throw rather than fall back to a weaker source: a key
    // that looks random and is not is worse than no key.
    private bool os_random(u8* buf, i32 n) { return uefi_random_bytes(buf, n); }
}
else {
    // No arm for this target. Add a `when os(...)` arm above rather
    // than letting it fall back to another platform's syscalls.
    tsmc_unsupported_target__add_a_when_os_arm _unsupported_random;
}

// picotls reaches for a syscall where there is one. Where there is not,
// it takes the same source the crypto builtins use, so there is one
// answer to "where does entropy come from" per target rather than two.
when os(uefi) || os(wasm) {
    private bool crypto_csprng_source(u8* buf, i32 n) { return os_random(buf, n); }
    private void crypto_install_csprng() { mc_csprng_set_source(crypto_csprng_source); }
}
else {
    private void crypto_install_csprng() { }
}

// Coerce a key/data argument to a byte Buffer: a Buffer passes through, a
// string is encoded as UTF-8.
private Value crypto_to_byte_buffer(VM* vm, Value v) {
    if is_bytes_like(v) { return v; }
    Value s = js_to_string_value(vm, v);
    vm_push(vm, s);
    str_buf sb;
    str_buf_init(&sb);
    str_to_bytes(&sb, sview(s), ENC_UTF8);
    Value b = buf_from_bytes(vm, sb.data, sb.len);
    str_buf_free(&sb);
    vm_pop(vm);
    return b;
}

// digest([encoding]): a Buffer of the raw bytes, or an encoded string when an
// encoding is given. Shared by Hash and Hmac.
private Value crypto_finalize_digest(VM* vm, u8* bytes, i32 dlen, Value encv) {
    Value b = buf_from_bytes(vm, bytes, dlen);
    if value_is_string(encv) {
        vm_push(vm, b);
        i32 enc = buf_parse_enc(encv, ENC_HEX);
        Value r = bytes_to_str(vm, value_as_object(b), enc, 0, dlen);
        vm_pop(vm);
        return r;
    }
    return b;
}

// A hash or HMAC is single-use: once digest() has run the accumulated state
// is spent, and quietly answering a second call would hand back a digest of
// something the caller did not ask about.
private bool crypto_spent(VM* vm, Value thisv) {
    if !value_is_object(thisv) { return false; }
    Value d;
    if !js_get_prop(value_as_object(thisv), bi_atom(vm, "%done"), &d) { return false; }
    return js_truthy(d);
}

private void crypto_mark_spent(VM* vm, Value thisv) {
    if !value_is_object(thisv) { return; }
    js_set_prop(value_as_object(thisv), bi_atom(vm, "%done"), value_bool(true));
}

// Constant-time comparison: the loop always runs the full length, so how long
// it takes says nothing about where the first difference is.
private Value nat_crypto_timing_safe_equal(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value av = arg_at(args, argc, 0);
    Value bv = arg_at(args, argc, 1);
    if !is_bytes_like(av) || !is_bytes_like(bv) {
        vm_throw_error(vm, ERR_TYPE, "timingSafeEqual expects two buffers");
        return value_undefined();
    }
    JsObject* a = value_as_object(av);
    JsObject* b = value_as_object(bv);
    i32 n = buf_len(a);
    if n != buf_len(b) {
        vm_throw_error(vm, ERR_RANGE, "Input buffers must have the same byte length");
        return value_undefined();
    }
    i32 diff = 0;
    for i32 i = 0; i < n; i++ {
        diff = diff | (buf_byte(a, i) ^ buf_byte(b, i));
    }
    return value_bool(diff == 0);
}

// randomInt(max) or randomInt(min, max): uniform over [min, max).
private Value nat_crypto_random_int(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i64 lo = 0;
    i64 hi = 0;
    if argc >= 2 && value_is_number(arg_at(args, argc, 1)) {
        lo = cast(i64, js_to_number(arg_at(args, argc, 0)));
        hi = cast(i64, js_to_number(arg_at(args, argc, 1)));
    } else {
        hi = cast(i64, js_to_number(arg_at(args, argc, 0)));
    }
    if hi <= lo {
        vm_throw_error(vm, ERR_RANGE, "The value of \"max\" is out of range");
        return value_undefined();
    }
    u64 span = cast(u64, hi - lo);
    // rejection sampling, so every value in the range is equally likely
    u64 limit = 0xFFFFFFFFFFFFFFFF - (0xFFFFFFFFFFFFFFFF % span) - 1;
    u64 r = 0;
    while true {
        u8[8] raw;
        ignore os_random(&raw[0], 8);
        r = 0;
        for i32 i = 0; i < 8; i++ { r = (r << 8) | cast(u64, raw[i]); }
        if r <= limit { break; }
    }
    return value_number(cast(f64, lo + cast(i64, r % span)));
}

// PBKDF2-HMAC: the derived key is the concatenation of blocks, each of which
// is `iterations` HMAC rounds XORed together.
private Value nat_crypto_pbkdf2_sync(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 iters = to_int_arg(arg_at(args, argc, 2));
    i32 keylen = to_int_arg(arg_at(args, argc, 3));
    i32 dlen = 20;
    Value dv = arg_at(args, argc, 4);
    if value_is_string(dv) { dlen = crypto_algo_id(sview(dv)); }
    if dlen < 0 {
        vm_throw_error(vm, ERR_TYPE, "Unknown digest");
        return value_undefined();
    }
    if iters < 1 || keylen < 0 {
        vm_throw_error(vm, ERR_RANGE, "Invalid iterations or key length");
        return value_undefined();
    }
    str_buf pw;
    str_buf_init(&pw);
    fs_data_bytes(vm, &pw, arg_at(args, argc, 0), ENC_UTF8);
    str_buf salt;
    str_buf_init(&salt);
    fs_data_bytes(vm, &salt, arg_at(args, argc, 1), ENC_UTF8);

    str_buf outbuf;
    str_buf_init(&outbuf);
    i32 blocks = (keylen + dlen - 1) / dlen;
    for i32 b = 1; b <= blocks; b++ {
        // U1 = HMAC(pw, salt || INT32BE(b))
        str_buf msg;
        str_buf_init(&msg);
        str_buf_add_bytes(&msg, salt.data, salt.len);
        str_buf_add_byte(&msg, cast(u8, (b >> 24) & 255));
        str_buf_add_byte(&msg, cast(u8, (b >> 16) & 255));
        str_buf_add_byte(&msg, cast(u8, (b >> 8) & 255));
        str_buf_add_byte(&msg, cast(u8, b & 255));
        u8[64] u;
        u8[64] acc;
        hmac_compute(dlen, pw.data, pw.len, msg.data, msg.len, &u[0]);
        str_buf_free(&msg);
        for i32 i = 0; i < dlen; i++ { acc[i] = u[i]; }
        for i32 it = 1; it < iters; it++ {
            u8[64] nxt;
            hmac_compute(dlen, pw.data, pw.len, &u[0], dlen, &nxt[0]);
            for i32 i = 0; i < dlen; i++ { u[i] = nxt[i]; acc[i] = acc[i] ^ nxt[i]; }
        }
        for i32 i = 0; i < dlen; i++ { str_buf_add_byte(&outbuf, acc[i]); }
    }
    Value r = buf_from_bytes(vm, outbuf.data, keylen);
    str_buf_free(&outbuf);
    str_buf_free(&salt);
    str_buf_free(&pw);
    return r;
}

private Value nat_crypto_get_hashes(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* a = js_new_array(&vm.heap, vm.array_proto);
    vm_push(vm, value_cell(&a.head));
    str[6] names = { "md5", "sha1", "sha224", "sha256", "sha384", "sha512" };
    for i32 i = 0; i < 6; i++ {
        js_array_set(a, i, new_str(vm, names[i]));
    }
    Value r = value_cell(&a.head);
    vm_pop(vm);
    return r;
}

// A Hash or Hmac keeps what update() gave it in "%buf", a Buffer with room
// to spare, and the bytes used in "%len": appending copies, and the room
// doubles when it runs out, so a large input costs its own size once.
private void hash_acc_init(VM* vm, JsObject* h) {
    JsObject* b = buf_new(vm, 256);
    Value bv = value_cell(&b.head);
    vm_push(vm, bv);
    props_set_desc(&h.props, bi_atom(vm, "%buf"), bv, 0);
    props_set_desc(&h.props, bi_atom(vm, "%len"), value_number(0.0), 0);
    vm_pop(vm);
}

// The accumulated bytes and their count, or null.
private u8* hash_acc_bytes(VM* vm, JsObject* h, i32* n) {
    *n = 0;
    Value bufv;
    Value lenv;
    if !js_get_prop(h, bi_atom(vm, "%buf"), &bufv) || !value_is_object(bufv) { return null; }
    if !js_get_prop(h, bi_atom(vm, "%len"), &lenv) || !value_is_number(lenv) { return null; }
    i32 cap;
    u8* p = ta_bytes(value_as_object(bufv), &cap);
    if p == null { return null; }
    *n = cast(i32, value_as_f64(lenv));
    return p;
}

private void hash_acc_append(VM* vm, JsObject* h, u8* data, i32 n) {
    if n <= 0 { return; }
    i32 len;
    u8* p = hash_acc_bytes(vm, h, &len);
    if p == null { return; }
    Value bufv;
    ignore js_get_prop(h, bi_atom(vm, "%buf"), &bufv);
    i32 cap;
    ignore ta_bytes(value_as_object(bufv), &cap);
    if len + n > cap {
        i32 ncap = cap < 256 ? 256 : cap;
        while ncap < len + n { ncap = ncap * 2; }
        JsObject* nb = buf_new(vm, ncap);
        Value nbv = value_cell(&nb.head);
        vm_push(vm, nbv);
        i32 got;
        u8* q = ta_bytes(nb, &got);
        // the old buffer, found again: buf_new may have collected
        u8* old = hash_acc_bytes(vm, h, &len);
        if len > 0 { memcpy(q, old, cast(i64, len)); }
        props_set_desc(&h.props, bi_atom(vm, "%buf"), nbv, 0);
        vm_pop(vm);
        p = q;
    }
    memcpy(p + len, data, cast(i64, n));
    props_set_desc(&h.props, bi_atom(vm, "%len"), value_number(cast(f64, len + n)), 0);
}

// A SHA-2 Hash keeps the algorithm's state, a cifra context, in the
// "%st" Buffer and hashes each update as it comes, as node does: a large
// body is hashed as it arrives, in constant memory, where keeping it
// until digest() grew a Buffer by doubling (zeroed, then copied into) and
// held all of it. MD5 and SHA-1, one-shot here, and Hmac keep the input.
private bool hash_streams(i32 id) { return id == 28 || id == 32 || id == 48 || id == 64; }

private i32 hash_state_size(i32 id) {
    if id <= 32 { return cast(i32, sizeof(cf_sha256_context)); }
    return cast(i32, sizeof(cf_sha512_context));
}

private void hash_state_init(i32 id, u8* st) {
    if id == 28 { cf_sha224_init(cast(cf_sha256_context*, st)); }
    else if id == 32 { cf_sha256_init(cast(cf_sha256_context*, st)); }
    else if id == 48 { cf_sha384_init(cast(cf_sha512_context*, st)); }
    else { cf_sha512_init(cast(cf_sha512_context*, st)); }
}

private void hash_state_update(i32 id, u8* st, u8* data, i32 n) {
    if n <= 0 { return; }
    if id == 28 { cf_sha224_update(cast(cf_sha256_context*, st), cast(void*, data), cast(u64, n)); }
    else if id == 32 { cf_sha256_update(cast(cf_sha256_context*, st), cast(void*, data), cast(u64, n)); }
    else if id == 48 { cf_sha384_update(cast(cf_sha512_context*, st), cast(void*, data), cast(u64, n)); }
    else { cf_sha512_update(cast(cf_sha512_context*, st), cast(void*, data), cast(u64, n)); }
}

private void hash_state_final(i32 id, u8* st, u8* out) {
    if id == 28 { cf_sha224_digest_final(cast(cf_sha256_context*, st), out); }
    else if id == 32 { cf_sha256_digest_final(cast(cf_sha256_context*, st), out); }
    else if id == 48 { cf_sha384_digest_final(cast(cf_sha512_context*, st), out); }
    else { cf_sha512_digest_final(cast(cf_sha512_context*, st), out); }
}

// The streaming state of a Hash and its algorithm, or null for one that
// keeps its input.
private u8* hash_state(VM* vm, JsObject* h, i32* id) {
    Value stv;
    if !js_get_prop(h, bi_atom(vm, "%st"), &stv) || !value_is_object(stv) { return null; }
    Value algov;
    if !js_get_prop(h, bi_atom(vm, "%algo"), &algov) || !value_is_number(algov) { return null; }
    *id = cast(i32, value_as_f64(algov));
    i32 cap;
    return ta_bytes(value_as_object(stv), &cap);
}

private Value nat_crypto_create_hash(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value algv = js_to_string_value(vm, arg_at(args, argc, 0));
    vm_push(vm, algv);
    i32 id = crypto_algo_id(sview(algv));
    if id < 0 {
        vm_pop(vm);
        vm_throw_error(vm, ERR_ERROR, "Digest method not supported");
        return value_undefined();
    }
    JsObject* h = js_new_object(&vm.heap, vm.crypto_hash_proto);
    vm_push(vm, value_cell(&h.head));
    if hash_streams(id) {
        JsObject* st = buf_new(vm, hash_state_size(id));
        vm_push(vm, value_cell(&st.head));     // storing the property may collect
        i32 cap;
        hash_state_init(id, ta_bytes(st, &cap));
        props_set_desc(&h.props, bi_atom(vm, "%st"), value_cell(&st.head), 0);
        vm_pop(vm);
    } else {
        hash_acc_init(vm, h);
    }
    props_set_desc(&h.props, bi_atom(vm, "%algo"), value_number(cast(f64, id)), 0);
    vm_pop(vm);   // h
    vm_pop(vm);   // algv
    return value_cell(&h.head);
}

// Appends the bytes of `data` (string in `enc`, or a Buffer) to the hash's
// accumulator.
private Value nat_hash_update(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    if !value_is_object(thisv) { return thisv; }
    if crypto_spent(vm, thisv) {
        vm_throw_error(vm, ERR_ERROR, "Digest already called");
        return value_undefined();
    }
    JsObject* self = value_as_object(thisv);
    Value data = arg_at(args, argc, 0);
    i32 sid = 0;
    if hash_state(vm, self, &sid) != null {
        // Nothing allocates between finding the state and hashing into it.
        if is_bytes_like(data) {
            JsObject* b = value_as_object(data);
            i32 n;
            u8* p = buf_ptr(b, &n);
            if p != null {
                hash_state_update(sid, hash_state(vm, self, &sid), p, n);
            } else {
                u8* tmp = alloc<u8>(n > 0 ? n : 1);
                for i32 i = 0; i < n; i++ { *(tmp + i) = cast(u8, buf_byte(b, i)); }
                hash_state_update(sid, hash_state(vm, self, &sid), tmp, n);
                free(tmp);
            }
        } else {
            i32 enc = buf_parse_enc(arg_at(args, argc, 1), ENC_UTF8);
            Value s = js_to_string_value(vm, data);
            vm_push(vm, s);
            str_buf sb;
            str_buf_init(&sb);
            str_to_bytes(&sb, sview(s), enc);
            hash_state_update(sid, hash_state(vm, self, &sid), sb.data, sb.len);
            str_buf_free(&sb);
            vm_pop(vm);
        }
        return thisv;
    }
    i32 have;
    if hash_acc_bytes(vm, self, &have) == null { return thisv; }
    if is_bytes_like(data) {
        JsObject* b = value_as_object(data);
        i32 n;
        u8* p = buf_ptr(b, &n);
        if p != null {
            // copied first: growing the accumulator may collect
            u8* tmp = alloc<u8>(n > 0 ? n : 1);
            if n > 0 { memcpy(tmp, p, cast(i64, n)); }
            hash_acc_append(vm, self, tmp, n);
            free(tmp);
        } else {
            u8* tmp = alloc<u8>(n > 0 ? n : 1);
            for i32 i = 0; i < n; i++ { *(tmp + i) = cast(u8, buf_byte(b, i)); }
            hash_acc_append(vm, self, tmp, n);
            free(tmp);
        }
    } else {
        i32 enc = buf_parse_enc(arg_at(args, argc, 1), ENC_UTF8);
        Value s = js_to_string_value(vm, data);
        vm_push(vm, s);
        str_buf sb;
        str_buf_init(&sb);
        str_to_bytes(&sb, sview(s), enc);
        hash_acc_append(vm, self, sb.data, sb.len);
        str_buf_free(&sb);
        vm_pop(vm);
    }
    return thisv;
}

private Value nat_hash_digest(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    if crypto_spent(vm, thisv) {
        vm_throw_error(vm, ERR_ERROR, "Digest already called");
        return value_undefined();
    }
    crypto_mark_spent(vm, thisv);
    if !value_is_object(thisv) { return value_undefined(); }
    JsObject* self = value_as_object(thisv);
    i32 sid = 0;
    u8* st = hash_state(vm, self, &sid);
    if st != null {
        u8[64] sdigest;
        hash_state_final(sid, st, &sdigest[0]);
        return crypto_finalize_digest(vm, &sdigest[0], sid, arg_at(args, argc, 0));
    }
    i32 n;
    u8* acc = hash_acc_bytes(vm, self, &n);
    if acc == null { return value_undefined(); }
    i32 id = 32;
    Value algov;
    if js_get_prop(self, bi_atom(vm, "%algo"), &algov) && value_is_number(algov) {
        id = cast(i32, value_as_f64(algov));
    }
    u8[64] digest;
    crypto_algo_hash(id, acc, n, &digest[0]);
    return crypto_finalize_digest(vm, &digest[0], id, arg_at(args, argc, 0));
}

private Value nat_crypto_create_hmac(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value algv = js_to_string_value(vm, arg_at(args, argc, 0));
    vm_push(vm, algv);
    i32 id = crypto_algo_id(sview(algv));
    if id < 0 {
        vm_pop(vm);
        // node reports an unknown HMAC algorithm as a TypeError, unlike the
        // plain-hash spelling
        vm_throw_error(vm, ERR_TYPE, "Unknown message authentication code");
        return value_undefined();
    }
    Value keybuf = crypto_to_byte_buffer(vm, arg_at(args, argc, 1));
    vm_push(vm, keybuf);
    JsObject* h = js_new_object(&vm.heap, vm.crypto_hmac_proto);
    vm_push(vm, value_cell(&h.head));
    hash_acc_init(vm, h);
    props_set_desc(&h.props, bi_atom(vm, "%algo"), value_number(cast(f64, id)), 0);
    props_set_desc(&h.props, bi_atom(vm, "%key"), keybuf, 0);
    vm_pop(vm);   // h
    vm_pop(vm);   // keybuf
    vm_pop(vm);   // algv
    return value_cell(&h.head);
}

private Value nat_hmac_digest(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    // Unlike Hash, an Hmac tolerates a second digest() call; the key material
    // is still there, so node answers rather than refusing.
    if !value_is_object(thisv) { return value_undefined(); }
    JsObject* self = value_as_object(thisv);
    Value keyv;
    i32 mlen;
    u8* macc = hash_acc_bytes(vm, self, &mlen);
    if macc == null { return value_undefined(); }
    if !js_get_prop(self, bi_atom(vm, "%key"), &keyv) || !is_bytes_like(keyv) { return value_undefined(); }
    i32 id = 32;
    Value algov;
    if js_get_prop(self, bi_atom(vm, "%algo"), &algov) && value_is_number(algov) {
        id = cast(i32, value_as_f64(algov));
    }
    JsObject* key = value_as_object(keyv);
    i32 klen = buf_len(key);
    u8* mbytes = alloc<u8>(mlen > 0 ? mlen : 1);
    if mlen > 0 { memcpy(mbytes, macc, cast(i64, mlen)); }
    u8* kbytes = alloc<u8>(klen > 0 ? klen : 1);
    for i32 i = 0; i < klen; i++ { *(kbytes + i) = cast(u8, buf_byte(key, i)); }
    u8[64] out;
    hmac_compute(id, kbytes, klen, mbytes, mlen, &out[0]);
    free(mbytes);
    free(kbytes);
    return crypto_finalize_digest(vm, &out[0], id, arg_at(args, argc, 0));
}

private Value nat_crypto_random_bytes(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 n = to_int_arg(arg_at(args, argc, 0));
    if n < 0 { n = 0; }
    u8* buf = alloc<u8>(n > 0 ? n : 1);
    if !os_random(buf, n) {
        free(buf);
        vm_throw_error(vm, ERR_ERROR, "randomBytes: no secure random source");
        return value_undefined();
    }
    Value r = buf_from_bytes(vm, buf, n);
    free(buf);
    return r;
}

// crypto.randomFillSync(buf[, offset[, size]]): fill buf in place with random
// bytes and return it. Accepts a Buffer (array-backed) or a typed array.
private Value nat_crypto_random_fill_sync(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value bufv = arg_at(args, argc, 0);
    if !value_is_object(bufv) {
        vm_throw_error(vm, ERR_TYPE, "randomFillSync: argument must be a Buffer or TypedArray");
        return value_undefined();
    }
    JsObject* o = value_as_object(bufv);
    bool is_ta = (o.obj_flags & OBJF_TYPEDARRAY) != 0;
    i32 len = is_ta ? ta_len(vm, o) : o.elen;
    i32 off = value_is_undefined(arg_at(args, argc, 1)) ? 0 : to_int_arg(arg_at(args, argc, 1));
    if off < 0 { off = 0; }
    if off > len { off = len; }
    i32 size = value_is_undefined(arg_at(args, argc, 2)) ? len - off : to_int_arg(arg_at(args, argc, 2));
    if size < 0 { size = 0; }
    if off + size > len { size = len - off; }
    if size > 0 {
        u8* rnd = alloc<u8>(size);
        if !os_random(rnd, size) {
            free(rnd);
            vm_throw_error(vm, ERR_ERROR, "randomFillSync: no secure random source");
            return value_undefined();
        }
        for i32 i = 0; i < size; i++ {
            i32 bv = cast(i32, rnd[i]);
            if is_ta { vm_ta_set(vm, o, off + i, value_int(bv)); }
            else { js_array_set(o, off + i, value_number(cast(f64, bv))); }
        }
        free(rnd);
    }
    return bufv;
}

private Value nat_crypto_random_uuid(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    u8[16] b;
    if !os_random(&b[0], 16) {
        vm_throw_error(vm, ERR_ERROR, "randomUUID: no secure random source");
        return value_undefined();
    }
    b[6] = cast(u8, (b[6] & 0x0F) | 0x40);   // version 4
    b[8] = cast(u8, (b[8] & 0x3F) | 0x80);   // variant 1
    str hexd = "0123456789abcdef";
    u8[36] out;
    i32 p = 0;
    for i32 i = 0; i < 16; i++ {
        if i == 4 || i == 6 || i == 8 || i == 10 { out[p] = cast(u8, '-'); p++; }
        out[p] = *(hexd.data + (b[i] >> 4)); p++;
        out[p] = *(hexd.data + (b[i] & 0xF)); p++;
    }
    str s;
    s.data = &out[0];
    s.len = 36;
    return new_str(vm, s);
}

private JsObject* build_crypto_module(VM* vm) {
    vm.crypto_hash_proto = js_new_object(&vm.heap, vm.object_proto);
    def_method(vm, vm.crypto_hash_proto, "update", &nat_hash_update);
    def_method(vm, vm.crypto_hash_proto, "digest", &nat_hash_digest);

    // Hmac shares update() (both accumulate into %buf); only digest differs.
    vm.crypto_hmac_proto = js_new_object(&vm.heap, vm.object_proto);
    def_method(vm, vm.crypto_hmac_proto, "update", &nat_hash_update);
    def_method(vm, vm.crypto_hmac_proto, "digest", &nat_hmac_digest);

    JsObject* mod;
    JsObject* ns = new_node_module(vm, &mod);
    def_node_export(vm, mod, ns, "createHash", &nat_crypto_create_hash);
    def_node_export(vm, mod, ns, "createHmac", &nat_crypto_create_hmac);
    def_node_export(vm, mod, ns, "randomBytes", &nat_crypto_random_bytes);
    def_node_export(vm, mod, ns, "randomFillSync", &nat_crypto_random_fill_sync);
    def_node_export(vm, mod, ns, "randomUUID", &nat_crypto_random_uuid);
    def_node_export(vm, mod, ns, "randomInt", &nat_crypto_random_int);
    def_node_export(vm, mod, ns, "timingSafeEqual", &nat_crypto_timing_safe_equal);
    def_node_export(vm, mod, ns, "pbkdf2Sync", &nat_crypto_pbkdf2_sync);
    def_node_export(vm, mod, ns, "getHashes", &nat_crypto_get_hashes);
    return ns;
}

// --- zlib -------------------------------------------------------------------
//
// zlib / gzip framing over the stdlib's raw DEFLATE (`deflate`/`inflate`).

private u32 zlib_adler32(u8* data, i32 n) {
    u32 a = 1;
    u32 b = 0;
    for i32 i = 0; i < n; i++ {
        a = (a + cast(u32, *(data + i))) % 65521;
        b = (b + a) % 65521;
    }
    return (b << 16) | a;
}

private u32 zlib_crc32(u8* data, i32 n) {
    u32 crc = 0xFFFFFFFF;
    for i32 i = 0; i < n; i++ {
        crc = crc ^ cast(u32, *(data + i));
        for i32 j = 0; j < 8; j++ {
            u32 mask = 0 - (crc & 1);
            crc = (crc >> 1) ^ (0xEDB88320 & mask);
        }
    }
    return crc ^ 0xFFFFFFFF;
}

// Raw DEFLATE compression; returns a heap buffer (caller frees) or null.
private u8* zlib_deflate_raw(u8* src, i32 n, i32* outlen) {
    i32 cap = n * 2 + 1024;
    while cap <= 268435456 {
        u8* dst = alloc<u8>(cap);
        i32 used = 0;
        i32 r = deflate(src, n, dst, cap, &used);
        if r == 0 { *outlen = used; return dst; }
        free(dst);
        if r != 0 - 1 { return null; }   // not an overflow: real error
        cap = cap * 2;
    }
    return null;
}

// Raw DEFLATE decompression; `hint` sizes the initial buffer (0 = default).
private u8* zlib_inflate_raw(u8* src, i32 n, i32 hint, i32* outlen) {
    i32 cap = hint > 0 ? hint : (n * 4 + 1024);
    if cap < 256 { cap = 256; }
    while cap <= 268435456 {
        u8* dst = alloc<u8>(cap);
        i32 srcused = 0;
        i32 dstused = 0;
        i32 r = inflate(src, n, dst, cap, &srcused, &dstused);
        if r == 0 { *outlen = dstused; return dst; }
        free(dst);
        cap = cap * 2;   // grow (error may be output overflow)
    }
    return null;
}

// Raw input bytes of a string (UTF-8) or Buffer; heap buffer, caller frees.
private u8* zlib_input(VM* vm, Value data, i32* outlen) {
    if is_bytes_like(data) {
        JsObject* b = value_as_object(data);
        i32 n = buf_len(b);
        u8* buf = alloc<u8>(n > 0 ? n : 1);
        for i32 i = 0; i < n; i++ { *(buf + i) = cast(u8, buf_byte(b, i)); }
        *outlen = n;
        return buf;
    }
    Value s = js_to_string_value(vm, data);
    vm_push(vm, s);
    str_buf sb;
    str_buf_init(&sb);
    str_to_bytes(&sb, sview(s), ENC_UTF8);
    i32 n = sb.len;
    u8* buf = alloc<u8>(n > 0 ? n : 1);
    if n > 0 { memcpy(buf, sb.data, cast(i64, n)); }
    str_buf_free(&sb);
    vm_pop(vm);
    *outlen = n;
    return buf;
}

private Value nat_zlib_deflate_raw(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 inlen = 0;
    u8* in = zlib_input(vm, arg_at(args, argc, 0), &inlen);
    i32 outlen = 0;
    u8* out = zlib_compress_raw(in, inlen, zlib_level_arg(vm, arg_at(args, argc, 1)), &outlen);
    free(in);
    if out == null { vm_throw_error(vm, ERR_ERROR, "deflate failed"); return value_undefined(); }
    Value r = buf_from_bytes(vm, out, outlen);
    free(out);
    return r;
}

private Value nat_zlib_inflate_raw(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 inlen = 0;
    u8* in = zlib_input(vm, arg_at(args, argc, 0), &inlen);
    i32 outlen = 0;
    u8* out = zlib_inflate_raw(in, inlen, 0, &outlen);
    free(in);
    if out == null { vm_throw_error(vm, ERR_ERROR, "incorrect data check"); return value_undefined(); }
    Value r = buf_from_bytes(vm, out, outlen);
    free(out);
    return r;
}

// The compression level from a `{ level }` option, or -1 for the default.
private i32 zlib_level_arg(VM* vm, Value opts) {
    if !value_is_object(opts) { return 0 - 1; }
    Value lv;
    if !vm_get_prop_value(vm, opts, bi_atom(vm, "level"), &lv) { return 0 - 1; }
    if !value_is_number(lv) { return 0 - 1; }
    return to_int_arg(lv);
}

// Level 0 means do not compress: the data goes into stored deflate blocks,
// which cost four bytes of framing each and nothing else. Callers ask for it
// when the input is already compressed and the CPU would be wasted.
private u8* zlib_store_raw(u8* src, i32 n, i32* outlen) {
    i32 blocks = n / 65535 + 1;
    u8* dst = alloc<u8>(n + blocks * 5 + 5);
    i32 at = 0;
    i32 pos = 0;
    while true {
        i32 chunk = n - pos;
        if chunk > 65535 { chunk = 65535; }
        bool last = pos + chunk >= n;
        *(dst + at) = last ? cast(u8, 1) : cast(u8, 0);   // BFINAL, BTYPE=00
        at++;
        *(dst + at) = cast(u8, chunk & 255);
        *(dst + at + 1) = cast(u8, (chunk >> 8) & 255);
        *(dst + at + 2) = cast(u8, (~chunk) & 255);
        *(dst + at + 3) = cast(u8, ((~chunk) >> 8) & 255);
        at += 4;
        if chunk > 0 { memcpy(dst + at, src + pos, cast(i64, chunk)); }
        at += chunk;
        pos += chunk;
        if last { break; }
    }
    *outlen = at;
    return dst;
}

// Raw deflate honouring the level: 0 stores, anything else compresses.
private u8* zlib_compress_raw(u8* src, i32 n, i32 level, i32* outlen) {
    if level == 0 { return zlib_store_raw(src, n, outlen); }
    return zlib_deflate_raw(src, n, outlen);
}

private Value nat_zlib_deflate(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 inlen = 0;
    u8* in = zlib_input(vm, arg_at(args, argc, 0), &inlen);
    i32 rawlen = 0;
    u8* raw = zlib_compress_raw(in, inlen, zlib_level_arg(vm, arg_at(args, argc, 1)), &rawlen);
    if raw == null { free(in); vm_throw_error(vm, ERR_ERROR, "deflate failed"); return value_undefined(); }
    u32 adler = zlib_adler32(in, inlen);
    free(in);
    i32 total = rawlen + 6;
    u8* out = alloc<u8>(total);
    *(out) = 0x78;
    *(out + 1) = 0x9C;
    memcpy(out + 2, raw, cast(i64, rawlen));
    free(raw);
    *(out + 2 + rawlen) = cast(u8, (adler >> 24) & 0xFF);
    *(out + 3 + rawlen) = cast(u8, (adler >> 16) & 0xFF);
    *(out + 4 + rawlen) = cast(u8, (adler >> 8) & 0xFF);
    *(out + 5 + rawlen) = cast(u8, adler & 0xFF);
    Value r = buf_from_bytes(vm, out, total);
    free(out);
    return r;
}

private Value nat_zlib_inflate(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 inlen = 0;
    u8* in = zlib_input(vm, arg_at(args, argc, 0), &inlen);
    if inlen < 6 { free(in); vm_throw_error(vm, ERR_ERROR, "incorrect header check"); return value_undefined(); }
    // skip the 2-byte zlib header; DEFLATE's end marker stops before the
    // 4-byte Adler trailer
    i32 outlen = 0;
    u8* out = zlib_inflate_raw(in + 2, inlen - 2, 0, &outlen);
    free(in);
    if out == null { vm_throw_error(vm, ERR_ERROR, "incorrect data check"); return value_undefined(); }
    Value r = buf_from_bytes(vm, out, outlen);
    free(out);
    return r;
}

private Value nat_zlib_gzip(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 inlen = 0;
    u8* in = zlib_input(vm, arg_at(args, argc, 0), &inlen);
    i32 rawlen = 0;
    u8* raw = zlib_compress_raw(in, inlen, zlib_level_arg(vm, arg_at(args, argc, 1)), &rawlen);
    if raw == null { free(in); vm_throw_error(vm, ERR_ERROR, "gzip failed"); return value_undefined(); }
    u32 crc = zlib_crc32(in, inlen);
    u32 isize = cast(u32, inlen);
    free(in);
    i32 total = 10 + rawlen + 8;
    u8* out = alloc<u8>(total);
    memset(cast(u8*, out), 0, cast(i64, total));
    *(out) = 0x1F;
    *(out + 1) = 0x8B;
    *(out + 2) = 0x08;   // CM = deflate
    // FLG (3), MTIME (4-7) = 0, XFL (8) = 0 already zeroed
    *(out + 9) = 0xFF;   // OS = unknown
    memcpy(out + 10, raw, cast(i64, rawlen));
    free(raw);
    i32 tp = 10 + rawlen;
    *(out + tp) = cast(u8, crc & 0xFF);
    *(out + tp + 1) = cast(u8, (crc >> 8) & 0xFF);
    *(out + tp + 2) = cast(u8, (crc >> 16) & 0xFF);
    *(out + tp + 3) = cast(u8, (crc >> 24) & 0xFF);
    *(out + tp + 4) = cast(u8, isize & 0xFF);
    *(out + tp + 5) = cast(u8, (isize >> 8) & 0xFF);
    *(out + tp + 6) = cast(u8, (isize >> 16) & 0xFF);
    *(out + tp + 7) = cast(u8, (isize >> 24) & 0xFF);
    Value r = buf_from_bytes(vm, out, total);
    free(out);
    return r;
}

private Value nat_zlib_gunzip(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 n = 0;
    u8* src = zlib_input(vm, arg_at(args, argc, 0), &n);
    if n < 18 || *(src) != 0x1F || *(src + 1) != 0x8B || *(src + 2) != 0x08 {
        free(src);
        vm_throw_error(vm, ERR_ERROR, "incorrect header check");
        return value_undefined();
    }
    u8 flg = *(src + 3);
    i32 pos = 10;
    if (flg & 4) != 0 {   // FEXTRA
        i32 xlen = cast(i32, *(src + pos)) | (cast(i32, *(src + pos + 1)) << 8);
        pos += 2 + xlen;
    }
    if (flg & 8) != 0 { while pos < n && *(src + pos) != 0 { pos++; } pos++; }    // FNAME
    if (flg & 16) != 0 { while pos < n && *(src + pos) != 0 { pos++; } pos++; }   // FCOMMENT
    if (flg & 2) != 0 { pos += 2; }                                              // FHCRC
    i32 isize = cast(i32, *(src + n - 4)) | (cast(i32, *(src + n - 3)) << 8)
        | (cast(i32, *(src + n - 2)) << 16) | (cast(i32, *(src + n - 1)) << 24);
    i32 deflate_len = n - pos - 8;
    i32 outlen = 0;
    u8* out = null;
    if deflate_len > 0 && pos < n { out = zlib_inflate_raw(src + pos, deflate_len, isize, &outlen); }
    free(src);
    if out == null { vm_throw_error(vm, ERR_ERROR, "incorrect data check"); return value_undefined(); }
    Value r = buf_from_bytes(vm, out, outlen);
    free(out);
    return r;
}

// unzipSync takes either wrapper. A gzip stream starts 1f 8b; a zlib one has
// deflate in the low nibble of its first byte and a two-byte header that is a
// multiple of 31. Anything else is neither.
private Value nat_zlib_unzip(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 n = 0;
    u8* src = zlib_input(vm, arg_at(args, argc, 0), &n);
    bool is_gzip = n >= 2 && *(src) == 0x1F && *(src + 1) == 0x8B;
    bool is_zlib = n >= 2 && (*(src) & 0x0F) == 8
        && ((cast(i32, *(src)) << 8) + cast(i32, *(src + 1))) % 31 == 0;
    free(src);
    if is_gzip { return nat_zlib_gunzip(vmp, callee, thisv, args, argc); }
    if is_zlib { return nat_zlib_inflate(vmp, callee, thisv, args, argc); }
    vm_throw_error(vm, ERR_ERROR, "incorrect header check");
    return value_undefined();
}

// The callback spellings: run the synchronous core, then deliver its result
// or its error to cb(err, value) on a later turn, as node does. Which core to
// run rides in env0, so one wrapper serves all four.
private Value nat_zlib_async(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    i32 which = value_as_int(value_as_native(callee).env0);
    Value cb = arg_at(args, argc, argc - 1);
    if !value_is_callable(cb) {
        vm_throw_error(vm, ERR_TYPE, "callback is not a function");
        return value_undefined();
    }
    i32 rm = gc_root_mark(&vm.heap);
    Value r = value_undefined();
    if which == 0 { r = nat_zlib_gzip(vmp, callee, thisv, args, argc); }
    else if which == 1 { r = nat_zlib_gunzip(vmp, callee, thisv, args, argc); }
    else if which == 2 { r = nat_zlib_deflate(vmp, callee, thisv, args, argc); }
    else if which == 3 { r = nat_zlib_inflate(vmp, callee, thisv, args, argc); }
    else { r = nat_zlib_unzip(vmp, callee, thisv, args, argc); }
    gc_root(&vm.heap, r);
    Value err = value_null();
    if vm.has_pending {
        err = vm.pending;
        vm.has_pending = false;
        vm.pending = value_undefined();
        gc_root(&vm.heap, err);
        r = value_undefined();
    }
    fs_schedule_cb(vm, cb, err, r);
    gc_root_reset(&vm.heap, rm);
    return value_undefined();
}

private void def_zlib_async(VM* vm, JsObject* mod, JsObject* ns, str name, i32 which) {
    JsNative* n = js_new_native(&vm.heap, &nat_zlib_async, name);
    n.env0 = value_int(which);
    Value v = value_cell(&n.head);
    props_set_desc(&mod.props, bi_atom(vm, name), v, PROP_DEFAULT);
    props_set_desc(&ns.props, bi_atom(vm, name), v, PROP_DEFAULT);
}

private JsObject* build_zlib_module(VM* vm) {
    JsObject* mod;
    JsObject* ns = new_node_module(vm, &mod);
    def_node_export(vm, mod, ns, "deflateRawSync", &nat_zlib_deflate_raw);
    def_node_export(vm, mod, ns, "inflateRawSync", &nat_zlib_inflate_raw);
    def_node_export(vm, mod, ns, "deflateSync", &nat_zlib_deflate);
    def_node_export(vm, mod, ns, "inflateSync", &nat_zlib_inflate);
    def_node_export(vm, mod, ns, "gzipSync", &nat_zlib_gzip);
    def_node_export(vm, mod, ns, "gunzipSync", &nat_zlib_gunzip);
    def_node_export(vm, mod, ns, "unzipSync", &nat_zlib_unzip);
    def_node_export(vm, mod, ns, "crc32", &nat_zlib_crc32);
    def_zlib_async(vm, mod, ns, "gzip", 0);
    def_zlib_async(vm, mod, ns, "gunzip", 1);
    def_zlib_async(vm, mod, ns, "deflate", 2);
    def_zlib_async(vm, mod, ns, "inflate", 3);
    def_zlib_async(vm, mod, ns, "unzip", 4);

    // zlib.constants: the level names callers pass as { level: ... }
    JsObject* consts = js_new_object(&vm.heap, vm.object_proto);
    vm_push(vm, value_cell(&consts.head));
    def_value_enum(vm, consts, "Z_NO_COMPRESSION", value_number(0.0));
    def_value_enum(vm, consts, "Z_BEST_SPEED", value_number(1.0));
    def_value_enum(vm, consts, "Z_BEST_COMPRESSION", value_number(9.0));
    def_value_enum(vm, consts, "Z_DEFAULT_COMPRESSION", value_number(-1.0));
    def_value_enum(vm, consts, "Z_NO_FLUSH", value_number(0.0));
    def_value_enum(vm, consts, "Z_FINISH", value_number(4.0));
    def_node_value(vm, mod, ns, "constants", value_cell(&consts.head));
    vm_pop(vm);
    return ns;
}

// --- core-module forms of globals (process / buffer / timers) ---------------

private void def_global_both(VM* vm, JsObject* mod, JsObject* ns, str name) {
    Value v = util_global(vm, name);
    props_set_desc(&mod.props, bi_atom(vm, name), v, PROP_DEFAULT);
    props_set_desc(&ns.props, bi_atom(vm, name), v, PROP_DEFAULT);
}

// `process` module: default is the process global; its own keys are also
// named exports (so `import { argv } from 'process'` works).
private JsObject* build_process_module(VM* vm) {
    Value proc = util_global(vm, "process");
    JsObject* ns = js_new_object(&vm.heap, null);
    gc_root(&vm.heap, value_cell(&ns.head));
    props_set_desc(&ns.props, bi_atom(vm, "default"), proc, PROP_DEFAULT);
    if value_is_object(proc) {
        JsObject* keys = vm_own_keys(vm, proc);
        vm_push(vm, value_cell(&keys.head));
        for i32 i = 0; i < keys.elen; i++ {
            Value kv = js_array_get(keys, i);
            u32 katom = atom_intern(&vm.atoms, sview(kv));
            Value v;
            if vm_get_prop_value(vm, proc, katom, &v) { props_set_desc(&ns.props, katom, v, PROP_DEFAULT); }
        }
        vm_pop(vm);
    }
    return ns;
}

private JsObject* build_buffer_module(VM* vm) {
    JsObject* mod = js_new_object(&vm.heap, vm.object_proto);
    vm_push(vm, value_cell(&mod.head));
    JsObject* ns = js_new_object(&vm.heap, null);
    gc_root(&vm.heap, value_cell(&ns.head));
    props_set_desc(&ns.props, bi_atom(vm, "default"), value_cell(&mod.head), PROP_DEFAULT);
    def_global_both(vm, mod, ns, "Buffer");
    def_node_export(vm, mod, ns, "atob", &nat_atob);
    def_node_export(vm, mod, ns, "btoa", &nat_btoa);
    def_node_export(vm, mod, ns, "isUtf8", &nat_buffer_isutf8);
    def_node_export(vm, mod, ns, "isAscii", &nat_buffer_isascii);
    def_node_value(vm, mod, ns, "kMaxLength", value_number(2147483647.0));
    vm_pop(vm);
    return ns;
}

private JsObject* build_timers_module(VM* vm) {
    JsObject* mod = js_new_object(&vm.heap, vm.object_proto);
    vm_push(vm, value_cell(&mod.head));
    JsObject* ns = js_new_object(&vm.heap, null);
    gc_root(&vm.heap, value_cell(&ns.head));
    props_set_desc(&ns.props, bi_atom(vm, "default"), value_cell(&mod.head), PROP_DEFAULT);
    def_global_both(vm, mod, ns, "setTimeout");
    def_global_both(vm, mod, ns, "clearTimeout");
    def_global_both(vm, mod, ns, "setInterval");
    def_global_both(vm, mod, ns, "clearInterval");
    def_global_both(vm, mod, ns, "queueMicrotask");
    vm_pop(vm);
    return ns;
}

// Returns the namespace of the named built-in module, or null. `name` has
// any `node:` prefix already stripped by the caller.
JsObject* builtins_node_module(VM* vm, str name) {
    if str_equal(name, "path") {
        if vm.node_path_ns == null { vm.node_path_ns = build_path_module(vm); }
        return vm.node_path_ns;
    }
    if str_equal(name, "fs") {
        if vm.node_fs_ns == null { vm.node_fs_ns = build_fs_module(vm); }
        return vm.node_fs_ns;
    }
    if str_equal(name, "fs/promises") {
        return builtins_fs_promises_module(vm);
    }
    if str_equal(name, "os") {
        if vm.node_os_ns == null { vm.node_os_ns = build_os_module(vm); }
        return vm.node_os_ns;
    }
    if str_equal(name, "events") {
        if vm.node_events_ns == null { vm.node_events_ns = build_events_module(vm); }
        return vm.node_events_ns;
    }
    if str_equal(name, "util") {
        if vm.node_util_ns == null { vm.node_util_ns = build_util_module(vm); }
        return vm.node_util_ns;
    }
    if str_equal(name, "crypto") {
        if vm.node_crypto_ns == null { vm.node_crypto_ns = build_crypto_module(vm); }
        return vm.node_crypto_ns;
    }
    if str_equal(name, "zlib") {
        if vm.node_zlib_ns == null { vm.node_zlib_ns = build_zlib_module(vm); }
        return vm.node_zlib_ns;
    }
    if str_equal(name, "process") {
        if vm.node_process_ns == null { vm.node_process_ns = build_process_module(vm); }
        return vm.node_process_ns;
    }
    if str_equal(name, "buffer") {
        if vm.node_buffer_ns == null { vm.node_buffer_ns = build_buffer_module(vm); }
        return vm.node_buffer_ns;
    }
    if str_equal(name, "timers") {
        if vm.node_timers_ns == null { vm.node_timers_ns = build_timers_module(vm); }
        return vm.node_timers_ns;
    }
    return null;
}

// --- URLSearchParams --------------------------------------------------------
//
// Ordered [name, value] string pairs in a hidden "%pairs" JS array.

private bool usp_unreserved(u8 c) {
    return (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9')
        || c == '*' || c == '-' || c == '.' || c == '_';
}
private void usp_encode(str_buf* out, str s) {
    str hexd = "0123456789ABCDEF";
    for i32 i = 0; i < s.len; i++ {
        u8 c = *(s.data + i);
        if c == ' ' { str_buf_add_byte(out, cast(u8, '+')); }
        else if usp_unreserved(c) { str_buf_add_byte(out, c); }
        else {
            str_buf_add_byte(out, cast(u8, '%'));
            str_buf_add_byte(out, *(hexd.data + (c >> 4)));
            str_buf_add_byte(out, *(hexd.data + (c & 0xF)));
        }
    }
}
private void usp_decode(str_buf* out, str s) {
    i32 i = 0;
    while i < s.len {
        u8 c = *(s.data + i);
        if c == '+' { str_buf_add_byte(out, cast(u8, ' ')); i++; }
        else if c == '%' && i + 2 < s.len {
            i32 hi = hex_val(*(s.data + i + 1));
            i32 lo = hex_val(*(s.data + i + 2));
            if hi >= 0 && lo >= 0 { str_buf_add_byte(out, cast(u8, (hi << 4) | lo)); i += 3; }
            else { str_buf_add_byte(out, c); i++; }
        } else { str_buf_add_byte(out, c); i++; }
    }
}

private JsObject* usp_pairs(VM* vm, Value thisv) {
    if !value_is_object(thisv) { return null; }
    Value p;
    if js_get_prop(value_as_object(thisv), bi_atom(vm, "%pairs"), &p) && value_is_array(p) {
        return value_as_object(p);
    }
    return null;
}

// Appends [name, val]; `pairs` and both values must be reachable/rooted.
private void usp_push_pair(VM* vm, JsObject* pairs, Value name, Value val) {
    JsObject* pair = js_new_array(&vm.heap, vm.array_proto);
    js_array_set(pairs, pairs.elen, value_cell(&pair.head));
    js_array_set(pair, 0, name);
    js_array_set(pair, 1, val);
}

private JsObject* usp_new(VM* vm) {
    JsObject* o = js_new_object(&vm.heap, vm.usp_proto);
    vm_push(vm, value_cell(&o.head));
    JsObject* pairs = js_new_array(&vm.heap, vm.array_proto);
    props_set_desc(&o.props, bi_atom(vm, "%pairs"), value_cell(&pairs.head), 0);
    vm_pop(vm);
    return o;
}

private void usp_parse_query(VM* vm, JsObject* pairs, str q) {
    i32 i = 0;
    while i < q.len {
        i32 start = i;
        while i < q.len && *(q.data + i) != '&' { i++; }
        str seg;
        seg.data = q.data + start;
        seg.len = i - start;
        if seg.len > 0 {
            i32 eq = -1;
            for i32 j = 0; j < seg.len; j++ { if *(seg.data + j) == '=' { eq = j; break; } }
            str k;
            str v;
            if eq < 0 { k = seg; v.data = seg.data; v.len = 0; }
            else { k.data = seg.data; k.len = eq; v.data = seg.data + eq + 1; v.len = seg.len - eq - 1; }
            str_buf kb;
            str_buf_init(&kb);
            usp_decode(&kb, k);
            Value kv = new_str(vm, str_buf_to_str(&kb));
            str_buf_free(&kb);
            vm_push(vm, kv);
            str_buf vb;
            str_buf_init(&vb);
            usp_decode(&vb, v);
            Value vv = new_str(vm, str_buf_to_str(&vb));
            str_buf_free(&vb);
            vm_push(vm, vv);
            usp_push_pair(vm, pairs, kv, vv);
            vm_pop(vm);
            vm_pop(vm);
        }
        i++;
    }
}

// Fills an existing USP object's pairs from an init value (string/array/
// object/URLSearchParams). `o` must be rooted by the caller.
private void usp_init_from(VM* vm, JsObject* o, Value init) {
    JsObject* pairs = usp_pairs(vm, value_cell(&o.head));
    if value_is_string(init) {
        str q = sview(init);
        if q.len > 0 && *(q.data) == '?' { q.data = q.data + 1; q.len = q.len - 1; }
        usp_parse_query(vm, pairs, q);
    } else if value_is_array(init) {
        JsObject* a = value_as_object(init);
        for i32 i = 0; i < a.elen; i++ {
            Value e = js_array_get(a, i);
            if value_is_array(e) {
                JsObject* ep = value_as_object(e);
                Value k = js_to_string_value(vm, js_array_get(ep, 0));
                vm_push(vm, k);
                Value v = js_to_string_value(vm, js_array_get(ep, 1));
                vm_push(vm, v);
                usp_push_pair(vm, pairs, k, v);
                vm_pop(vm);
                vm_pop(vm);
            }
        }
    } else if value_is_map(init) || value_is_generator(init) {
        // a Map or a generator is its own cell kind rather than an object, so
        // it is drained through the iterator protocol like Array.from does
        Value conv = init;
        if combinator_list(vm, &conv, "URLSearchParams expects an iterable") {
            JsObject* a = value_as_object(conv);
            vm_push(vm, conv);
            for i32 i = 0; i < a.elen; i++ {
                Value e = js_array_get(a, i);
                if !value_is_array(e) { continue; }
                JsObject* ep = value_as_object(e);
                Value k = js_to_string_value(vm, js_array_get(ep, 0));
                vm_push(vm, k);
                Value v = js_to_string_value(vm, js_array_get(ep, 1));
                vm_push(vm, v);
                usp_push_pair(vm, pairs, k, v);
                vm_pop(vm);
                vm_pop(vm);
            }
            vm_pop(vm);
        }
    } else if value_is_object(init) {
        JsObject* other = usp_pairs(vm, init);
        if other != null {
            for i32 i = 0; i < other.elen; i++ {
                JsObject* pair = value_as_object(js_array_get(other, i));
                usp_push_pair(vm, pairs, js_array_get(pair, 0), js_array_get(pair, 1));
            }
        } else {
            JsObject* keys = vm_own_keys(vm, init);
            vm_push(vm, value_cell(&keys.head));
            for i32 i = 0; i < keys.elen; i++ {
                Value kk = js_array_get(keys, i);
                vm_push(vm, kk);
                Value vv;
                if vm_get_prop_value(vm, init, atom_intern(&vm.atoms, sview(kk)), &vv) {
                    Value vs = js_to_string_value(vm, vv);
                    vm_push(vm, vs);
                    usp_push_pair(vm, pairs, kk, vs);
                    vm_pop(vm);
                }
                vm_pop(vm);
            }
            vm_pop(vm);
        }
    }
}

private Value nat_usp_ctor(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* o = usp_new(vm);
    vm_push(vm, value_cell(&o.head));
    usp_init_from(vm, o, arg_at(args, argc, 0));
    vm_pop(vm);
    return value_cell(&o.head);
}

private Value nat_usp_get(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value namev = js_to_string_value(vm, arg_at(args, argc, 0));
    vm_push(vm, namev);
    JsObject* pairs = usp_pairs(vm, thisv);
    Value r = value_null();
    if pairs != null {
        for i32 i = 0; i < pairs.elen; i++ {
            JsObject* pair = value_as_object(js_array_get(pairs, i));
            if js_strict_eq(js_array_get(pair, 0), namev) { r = js_array_get(pair, 1); break; }
        }
    }
    vm_pop(vm);
    return r;
}

private Value nat_usp_getall(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value namev = js_to_string_value(vm, arg_at(args, argc, 0));
    vm_push(vm, namev);
    JsObject* out = js_new_array(&vm.heap, vm.array_proto);
    vm_push(vm, value_cell(&out.head));
    JsObject* pairs = usp_pairs(vm, thisv);
    if pairs != null {
        i32 n = 0;
        for i32 i = 0; i < pairs.elen; i++ {
            JsObject* pair = value_as_object(js_array_get(pairs, i));
            if js_strict_eq(js_array_get(pair, 0), namev) { js_array_set(out, n, js_array_get(pair, 1)); n++; }
        }
    }
    Value r = value_cell(&out.head);
    vm_pop(vm);
    vm_pop(vm);
    return r;
}

private Value nat_usp_has(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value namev = js_to_string_value(vm, arg_at(args, argc, 0));
    vm_push(vm, namev);
    JsObject* pairs = usp_pairs(vm, thisv);
    bool found = false;
    if pairs != null {
        for i32 i = 0; i < pairs.elen; i++ {
            JsObject* pair = value_as_object(js_array_get(pairs, i));
            if js_strict_eq(js_array_get(pair, 0), namev) { found = true; break; }
        }
    }
    vm_pop(vm);
    return value_bool(found);
}

private Value nat_usp_append(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value k = js_to_string_value(vm, arg_at(args, argc, 0));
    vm_push(vm, k);
    Value v = js_to_string_value(vm, arg_at(args, argc, 1));
    vm_push(vm, v);
    JsObject* pairs = usp_pairs(vm, thisv);
    if pairs != null { usp_push_pair(vm, pairs, k, v); }
    vm_pop(vm);
    vm_pop(vm);
    usp_sync(vm, thisv);
    return value_undefined();
}

// Removes every pair with `name` from the pairs array (compacting in place).
private void usp_remove(JsObject* pairs, Value name) {
    i32 w = 0;
    for i32 i = 0; i < pairs.elen; i++ {
        Value e = js_array_get(pairs, i);
        JsObject* pair = value_as_object(e);
        if !js_strict_eq(js_array_get(pair, 0), name) {
            js_array_set(pairs, w, e);
            w++;
        }
    }
    js_array_set_length(pairs, w);
}

private Value nat_usp_delete(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value namev = js_to_string_value(vm, arg_at(args, argc, 0));
    vm_push(vm, namev);
    JsObject* pairs = usp_pairs(vm, thisv);
    if pairs != null { usp_remove(pairs, namev); }
    vm_pop(vm);
    usp_sync(vm, thisv);
    return value_undefined();
}

private Value nat_usp_set(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value k = js_to_string_value(vm, arg_at(args, argc, 0));
    vm_push(vm, k);
    Value v = js_to_string_value(vm, arg_at(args, argc, 1));
    vm_push(vm, v);
    JsObject* pairs = usp_pairs(vm, thisv);
    if pairs != null {
        // set the first matching pair in place (preserving position) and
        // drop the rest; append if none matched (WHATWG set semantics).
        i32 first = -1;
        for i32 i = 0; i < pairs.elen; i++ {
            if js_strict_eq(js_array_get(value_as_object(js_array_get(pairs, i)), 0), k) { first = i; break; }
        }
        if first < 0 {
            usp_push_pair(vm, pairs, k, v);
        } else {
            js_array_set(value_as_object(js_array_get(pairs, first)), 1, v);
            i32 w = first + 1;
            for i32 i = first + 1; i < pairs.elen; i++ {
                Value e = js_array_get(pairs, i);
                if !js_strict_eq(js_array_get(value_as_object(e), 0), k) { js_array_set(pairs, w, e); w++; }
            }
            js_array_set_length(pairs, w);
        }
    }
    vm_pop(vm);
    vm_pop(vm);
    usp_sync(vm, thisv);
    return value_undefined();
}

private Value nat_usp_tostring(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    str_buf out;
    str_buf_init(&out);
    JsObject* pairs = usp_pairs(vm, thisv);
    if pairs != null {
        for i32 i = 0; i < pairs.elen; i++ {
            if i > 0 { str_buf_add_byte(&out, cast(u8, '&')); }
            JsObject* pair = value_as_object(js_array_get(pairs, i));
            usp_encode(&out, sview(js_array_get(pair, 0)));
            str_buf_add_byte(&out, cast(u8, '='));
            usp_encode(&out, sview(js_array_get(pair, 1)));
        }
    }
    Value r = new_str(vm, str_buf_to_str(&out));
    str_buf_free(&out);
    return r;
}

private Value nat_usp_sort(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* pairs = usp_pairs(vm, thisv);
    if pairs != null {
        // stable insertion sort by key bytes
        for i32 i = 1; i < pairs.elen; i++ {
            Value cur = js_array_get(pairs, i);
            str ck = sview(js_array_get(value_as_object(cur), 0));
            i32 j = i - 1;
            while j >= 0 {
                str jk = sview(js_array_get(value_as_object(js_array_get(pairs, j)), 0));
                if js_str_cmp(jk, ck) <= 0 { break; }
                js_array_set(pairs, j + 1, js_array_get(pairs, j));
                j--;
            }
            js_array_set(pairs, j + 1, cur);
        }
    }
    usp_sync(vm, thisv);
    return value_undefined();
}

private Value nat_usp_foreach(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value cb = arg_at(args, argc, 0);
    if !value_is_callable(cb) { return value_undefined(); }
    JsObject* pairs = usp_pairs(vm, thisv);
    if pairs == null { return value_undefined(); }
    for i32 i = 0; i < pairs.elen; i++ {
        JsObject* pair = value_as_object(js_array_get(pairs, i));
        Value[3] cargs;
        cargs[0] = js_array_get(pair, 1);
        cargs[1] = js_array_get(pair, 0);
        cargs[2] = thisv;
        ignore vm_call_value(vm, cb, arg_at(args, argc, 1), &cargs[0], 3);
        if vm.has_pending { break; }
    }
    return value_undefined();
}

private Value nat_usp_size(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* pairs = usp_pairs(vm, thisv);
    if pairs == null { return value_number(0.0); }
    return value_number(cast(f64, pairs.elen));
}

// Builds an array of keys / values / [k,v] pairs, then an index iterator.
private Value usp_iter(VM* vm, Value thisv, i32 mode) {
    JsObject* out = js_new_array(&vm.heap, vm.array_proto);
    vm_push(vm, value_cell(&out.head));
    JsObject* pairs = usp_pairs(vm, thisv);
    if pairs != null {
        for i32 i = 0; i < pairs.elen; i++ {
            JsObject* pair = value_as_object(js_array_get(pairs, i));
            if mode == 0 { js_array_set(out, i, js_array_get(pair, 0)); }
            else if mode == 1 { js_array_set(out, i, js_array_get(pair, 1)); }
            else {
                JsObject* e = js_new_array(&vm.heap, vm.array_proto);
                js_array_set(out, i, value_cell(&e.head));
                js_array_set(e, 0, js_array_get(pair, 0));
                js_array_set(e, 1, js_array_get(pair, 1));
            }
        }
    }
    Value it = make_index_iterator(vm, value_cell(&out.head), 0);
    vm_pop(vm);
    return it;
}
private Value nat_usp_keys(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return usp_iter(as_vm(vmp), thisv, 0);
}
private Value nat_usp_values(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return usp_iter(as_vm(vmp), thisv, 1);
}
private Value nat_usp_entries(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return usp_iter(as_vm(vmp), thisv, 2);
}

// --- URL --------------------------------------------------------------------

struct UrlParts {
    str scheme; str user; str pass; str host; str port;
    str path; str query; str hash;
    bool has_authority; bool has_query; bool has_hash;
}

private bool url_scheme_char(u8 c) {
    return (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9')
        || c == '+' || c == '.' || c == '-';
}
private bool is_origin_scheme(str s) {
    return str_equal(s, "http") || str_equal(s, "https") || str_equal(s, "ws")
        || str_equal(s, "wss") || str_equal(s, "ftp");
}
private bool is_default_port(str scheme, str port) {
    if port.len == 0 { return false; }
    i32 pn = 0;
    for i32 i = 0; i < port.len; i++ {
        u8 c = *(port.data + i);
        if c < '0' || c > '9' { return false; }
        pn = pn * 10 + cast(i32, c - '0');
    }
    if str_equal(scheme, "http") || str_equal(scheme, "ws") { return pn == 80; }
    if str_equal(scheme, "https") || str_equal(scheme, "wss") { return pn == 443; }
    if str_equal(scheme, "ftp") { return pn == 21; }
    return false;
}

// Parses an absolute URL (must start with `scheme:`). Views into `s`.
private bool parse_absolute(str s, UrlParts* out) {
    out.user.len = 0; out.pass.len = 0; out.host.len = 0; out.port.len = 0;
    out.path.len = 0; out.query.len = 0; out.hash.len = 0;
    out.user.data = s.data; out.pass.data = s.data; out.host.data = s.data;
    out.port.data = s.data; out.path.data = s.data; out.query.data = s.data; out.hash.data = s.data;
    out.has_authority = false; out.has_query = false; out.has_hash = false;
    if s.len == 0 { return false; }
    u8 c0 = *(s.data);
    if !((c0 >= 'A' && c0 <= 'Z') || (c0 >= 'a' && c0 <= 'z')) { return false; }
    i32 colon = -1;
    i32 j = 1;
    while j < s.len {
        u8 c = *(s.data + j);
        if c == ':' { colon = j; break; }
        if !url_scheme_char(c) { break; }
        j++;
    }
    if colon < 0 { return false; }
    out.scheme.data = s.data;
    out.scheme.len = colon;
    i32 i = colon + 1;
    if i + 1 < s.len && *(s.data + i) == '/' && *(s.data + i + 1) == '/' {
        out.has_authority = true;
        i += 2;
        i32 astart = i;
        while i < s.len {
            u8 c = *(s.data + i);
            if c == '/' || c == '?' || c == '#' { break; }
            i++;
        }
        str auth;
        auth.data = s.data + astart;
        auth.len = i - astart;
        i32 at = -1;
        for i32 k = 0; k < auth.len; k++ { if *(auth.data + k) == '@' { at = k; } }
        str hostport;
        if at >= 0 {
            str ui;
            ui.data = auth.data;
            ui.len = at;
            i32 uc = -1;
            for i32 k = 0; k < ui.len; k++ { if *(ui.data + k) == ':' { uc = k; break; } }
            if uc < 0 { out.user = ui; }
            else {
                out.user.data = ui.data; out.user.len = uc;
                out.pass.data = ui.data + uc + 1; out.pass.len = ui.len - uc - 1;
            }
            hostport.data = auth.data + at + 1;
            hostport.len = auth.len - at - 1;
        } else { hostport = auth; }
        i32 pc = -1;
        for i32 k = 0; k < hostport.len; k++ { if *(hostport.data + k) == ':' { pc = k; } }
        if pc < 0 { out.host = hostport; }
        else {
            out.host.data = hostport.data; out.host.len = pc;
            out.port.data = hostport.data + pc + 1; out.port.len = hostport.len - pc - 1;
        }
    }
    i32 pstart = i;
    while i < s.len && *(s.data + i) != '?' && *(s.data + i) != '#' { i++; }
    out.path.data = s.data + pstart;
    out.path.len = i - pstart;
    if i < s.len && *(s.data + i) == '?' {
        out.has_query = true;
        i++;
        i32 qstart = i;
        while i < s.len && *(s.data + i) != '#' { i++; }
        out.query.data = s.data + qstart;
        out.query.len = i - qstart;
    }
    if i < s.len && *(s.data + i) == '#' {
        out.has_hash = true;
        out.hash.data = s.data + i + 1;
        out.hash.len = s.len - i - 1;
    }
    return true;
}

private void url_append_authority(str_buf* b, UrlParts* p, str port) {
    if p.user.len > 0 || p.pass.len > 0 {
        str_buf_add(b, p.user);
        if p.pass.len > 0 { str_buf_add_byte(b, cast(u8, ':')); str_buf_add(b, p.pass); }
        str_buf_add_byte(b, cast(u8, '@'));
    }
    str_buf_add(b, p.host);
    if port.len > 0 { str_buf_add_byte(b, cast(u8, ':')); str_buf_add(b, port); }
}

// Removes `.` and `..` segments from a URL path. An EMPTY segment is left
// alone: "//p" and "/p" are different paths, unlike in a file system. A `.`
// or `..` in final position still leaves the path ending in a separator.
private void url_path_norm(str_buf* out, str p) {
    bool abs = p.len > 0 && *(p.data) == '/';
    Vec<str> segs = vec_new<str>(8);
    str empty;
    empty.data = p.data;
    empty.len = 0;
    i32 i = abs ? 1 : 0;
    while true {
        i32 start = i;
        while i < p.len && *(p.data + i) != '/' { i++; }
        str seg;
        seg.data = p.data + start;
        seg.len = i - start;
        bool last = i >= p.len;
        bool dot = seg.len == 1 && *(seg.data) == '.';
        bool dd = seg.len == 2 && *(seg.data) == '.' && *(seg.data + 1) == '.';
        if dd {
            if segs.len > 0 { segs.len = segs.len - 1; }
            if last { vec_push(&segs, empty); }
        } else if dot {
            if last { vec_push(&segs, empty); }
        } else {
            vec_push(&segs, seg);
        }
        if last { break; }
        i++;
    }
    if abs { str_buf_add_byte(out, cast(u8, '/')); }
    for i32 k = 0; k < segs.len; k++ {
        if k > 0 { str_buf_add_byte(out, cast(u8, '/')); }
        str_buf_add(out, vec_get(&segs, k));
    }
    vec_free(&segs);
}

// --- URL: a live object, not a snapshot -------------------------------------
//
// The components live in hidden `%` slots (which stay out of enumeration) and
// every public property is an accessor over them. Assigning to one is
// therefore visible through all the others -- including searchParams, which
// writes its serialisation back into the query.

private bool url_special(str scheme) {
    return is_origin_scheme(scheme) || str_equal(scheme, "file");
}

// Percent-encode sets. They differ only in which ASCII punctuation is
// allowed to stand; everything outside printable ASCII is always escaped.
const i32 PCT_FRAG = 0;
const i32 PCT_QUERY = 1;
const i32 PCT_PATH = 2;
const i32 PCT_USER = 3;

private bool url_pct_needed(i32 kind, u8 c) {
    if c <= 0x20 || c >= 0x7f { return true; }
    if c == '"' || c == '<' || c == '>' { return true; }
    if c == '`' { return kind != PCT_QUERY; }
    if c == '#' { return kind != PCT_FRAG; }
    if kind == PCT_PATH || kind == PCT_USER {
        if c == '?' || c == '{' || c == '}' { return true; }
    }
    if kind == PCT_USER {
        if c == '/' || c == ':' || c == ';' || c == '=' || c == '@'
            || c == '[' || c == ']' || c == '^' || c == '|' { return true; }
        if c == cast(u8, 92) { return true; }
    }
    return false;
}

// An existing %XX sequence is left alone rather than escaped again, so a
// round trip through the parser does not keep growing the string.
private void url_pct_into(str_buf* out, str s, i32 kind) {
    str hexd = "0123456789ABCDEF";
    i32 i = 0;
    while i < s.len {
        u8 c = *(s.data + i);
        if c == '%' && i + 2 < s.len
            && hex_val(*(s.data + i + 1)) >= 0 && hex_val(*(s.data + i + 2)) >= 0 {
            str_buf_add_byte(out, c);
            str_buf_add_byte(out, *(s.data + i + 1));
            str_buf_add_byte(out, *(s.data + i + 2));
            i += 3;
        } else if url_pct_needed(kind, c) {
            str_buf_add_byte(out, cast(u8, '%'));
            str_buf_add_byte(out, *(hexd.data + (c >> 4)));
            str_buf_add_byte(out, *(hexd.data + (c & 0xF)));
            i++;
        } else {
            str_buf_add_byte(out, c);
            i++;
        }
    }
}

private void url_lower_into(str_buf* out, str s) {
    for i32 i = 0; i < s.len; i++ {
        u8 c = *(s.data + i);
        if c >= 'A' && c <= 'Z' { c = cast(u8, c + 32); }
        str_buf_add_byte(out, c);
    }
}

private str url_slot(VM* vm, JsObject* o, str name) {
    str e;
    e.data = null;
    e.len = 0;
    Value v;
    if js_get_prop(o, bi_atom(vm, name), &v) && value_is_string(v) { return sview(v); }
    return e;
}

private bool url_flag(VM* vm, JsObject* o, str name) {
    Value v;
    if !js_get_prop(o, bi_atom(vm, name), &v) { return false; }
    return js_truthy(v);
}

private void url_put(VM* vm, JsObject* o, str name, str v) {
    props_set_desc(&o.props, bi_atom(vm, name), new_str(vm, v), 0);
}

private void url_put_flag(VM* vm, JsObject* o, str name, bool b) {
    props_set_desc(&o.props, bi_atom(vm, name), value_bool(b), 0);
}

// The port a URL reports: empty when it is the scheme's default.
private str url_eff_port(VM* vm, JsObject* o) {
    str port = url_slot(vm, o, "%po");
    if is_default_port(url_slot(vm, o, "%sc"), port) { port.len = 0; }
    return port;
}

private void url_authority_into(VM* vm, str_buf* b, JsObject* o) {
    str user = url_slot(vm, o, "%us");
    str pass = url_slot(vm, o, "%pw");
    if user.len > 0 || pass.len > 0 {
        str_buf_add(b, user);
        if pass.len > 0 { str_buf_add_byte(b, cast(u8, ':')); str_buf_add(b, pass); }
        str_buf_add_byte(b, cast(u8, '@'));
    }
    str_buf_add(b, url_slot(vm, o, "%ho"));
    str port = url_eff_port(vm, o);
    if port.len > 0 { str_buf_add_byte(b, cast(u8, ':')); str_buf_add(b, port); }
}

private void url_href_into(VM* vm, str_buf* b, JsObject* o) {
    str_buf_add(b, url_slot(vm, o, "%sc"));
    str_buf_add_byte(b, cast(u8, ':'));
    if url_flag(vm, o, "%au") {
        str_buf_add(b, "//");
        url_authority_into(vm, b, o);
    }
    str_buf_add(b, url_slot(vm, o, "%pa"));
    if url_flag(vm, o, "%hq") {
        str_buf_add_byte(b, cast(u8, '?'));
        str_buf_add(b, url_slot(vm, o, "%qy"));
    }
    if url_flag(vm, o, "%hf") {
        str_buf_add_byte(b, cast(u8, '#'));
        str_buf_add(b, url_slot(vm, o, "%fr"));
    }
}

// Writes the parsed components into the object's slots, normalising as it
// goes: scheme and host lower-cased, path collapsed, and each component
// escaped for the place it will appear.
private void url_store(VM* vm, JsObject* o, UrlParts* p) {
    str_buf b;
    str_buf_init(&b);
    url_lower_into(&b, p.scheme);
    url_put(vm, o, "%sc", str_buf_to_str(&b));
    str_buf_free(&b);

    str_buf hb;
    str_buf_init(&hb);
    url_lower_into(&hb, p.host);
    url_put(vm, o, "%ho", str_buf_to_str(&hb));
    str_buf_free(&hb);

    str_buf ub;
    str_buf_init(&ub);
    url_pct_into(&ub, p.user, PCT_USER);
    url_put(vm, o, "%us", str_buf_to_str(&ub));
    str_buf_free(&ub);

    str_buf pb;
    str_buf_init(&pb);
    url_pct_into(&pb, p.pass, PCT_USER);
    url_put(vm, o, "%pw", str_buf_to_str(&pb));
    str_buf_free(&pb);

    url_put(vm, o, "%po", p.port);
    url_put_flag(vm, o, "%au", p.has_authority);

    str_buf nb;
    str_buf_init(&nb);
    str path = p.path;
    if p.has_authority && path.len == 0 { path = "/"; }
    str_buf norm;
    str_buf_init(&norm);
    if p.has_authority { url_path_norm(&norm, path); } else { str_buf_add(&norm, path); }
    url_pct_into(&nb, str_buf_to_str(&norm), PCT_PATH);
    url_put(vm, o, "%pa", str_buf_to_str(&nb));
    str_buf_free(&norm);
    str_buf_free(&nb);

    str_buf qb;
    str_buf_init(&qb);
    url_pct_into(&qb, p.query, PCT_QUERY);
    url_put(vm, o, "%qy", str_buf_to_str(&qb));
    str_buf_free(&qb);
    url_put_flag(vm, o, "%hq", p.has_query);

    str_buf fb;
    str_buf_init(&fb);
    url_pct_into(&fb, p.hash, PCT_FRAG);
    url_put(vm, o, "%fr", str_buf_to_str(&fb));
    str_buf_free(&fb);
    url_put_flag(vm, o, "%hf", p.has_hash);
}

private JsObject* build_url(VM* vm, UrlParts* p) {
    JsObject* o = js_new_object(&vm.heap, vm.url_proto);
    vm_push(vm, value_cell(&o.head));
    url_store(vm, o, p);
    vm_pop(vm);
    return o;
}

// --- searchParams, kept in step with the query ------------------------------

// Serialises a linked URLSearchParams back into its URL's query. Called after
// every mutation, which is what makes u.searchParams.set(...) show up in
// u.href.
private void usp_sync(VM* vm, Value uspv) {
    if !value_is_object(uspv) { return; }
    Value ov;
    if !js_get_prop(value_as_object(uspv), bi_atom(vm, "%url"), &ov) { return; }
    if !value_is_object(ov) { return; }
    JsObject* url = value_as_object(ov);
    JsObject* pairs = usp_pairs(vm, uspv);
    if pairs == null { return; }
    str_buf b;
    str_buf_init(&b);
    for i32 i = 0; i < pairs.elen; i++ {
        Value e = js_array_get(pairs, i);
        if !value_is_array(e) { continue; }
        JsObject* pr = value_as_object(e);
        if b.len > 0 { str_buf_add_byte(&b, cast(u8, '&')); }
        Value k = js_array_get(pr, 0);
        Value v = js_array_get(pr, 1);
        if value_is_string(k) { usp_encode(&b, sview(k)); }
        str_buf_add_byte(&b, cast(u8, '='));
        if value_is_string(v) { usp_encode(&b, sview(v)); }
    }
    url_put(vm, url, "%qy", str_buf_to_str(&b));
    url_put_flag(vm, url, "%hq", b.len > 0);
    str_buf_free(&b);
}

// Re-reads the query into an already-handed-out searchParams object, so a
// direct assignment to .search or .href is visible through it.
private void url_refresh_params(VM* vm, JsObject* o) {
    Value spv;
    if !js_get_prop(o, bi_atom(vm, "%sp"), &spv) { return; }
    if !value_is_object(spv) { return; }
    JsObject* pairs = usp_pairs(vm, spv);
    if pairs == null { return; }
    pairs.elen = 0;
    usp_parse_query(vm, pairs, url_slot(vm, o, "%qy"));
}

private Value nat_url_get_searchparams(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    if !value_is_object(thisv) { return value_undefined(); }
    JsObject* o = value_as_object(thisv);
    Value spv;
    if js_get_prop(o, bi_atom(vm, "%sp"), &spv) && value_is_object(spv) { return spv; }
    JsObject* sp = usp_new(vm);
    vm_push(vm, value_cell(&sp.head));
    props_set_desc(&sp.props, bi_atom(vm, "%url"), thisv, 0);
    usp_parse_query(vm, usp_pairs(vm, value_cell(&sp.head)), url_slot(vm, o, "%qy"));
    props_set_desc(&o.props, bi_atom(vm, "%sp"), value_cell(&sp.head), 0);
    vm_pop(vm);
    return value_cell(&sp.head);
}

// --- accessors --------------------------------------------------------------

private JsObject* url_this(Value thisv) {
    if !value_is_object(thisv) { return null; }
    return value_as_object(thisv);
}

private Value nat_url_get_protocol(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* o = url_this(thisv);
    if o == null { return value_undefined(); }
    str_buf b;
    str_buf_init(&b);
    str_buf_add(&b, url_slot(vm, o, "%sc"));
    str_buf_add_byte(&b, cast(u8, ':'));
    Value r = new_str(vm, str_buf_to_str(&b));
    str_buf_free(&b);
    return r;
}

private Value nat_url_set_protocol(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* o = url_this(thisv);
    if o == null { return value_undefined(); }
    Value sv = js_to_string_value(vm, arg_at(args, argc, 0));
    vm_push(vm, sv);
    str s = sview(sv);
    if s.len > 0 && *(s.data + s.len - 1) == ':' { s.len = s.len - 1; }
    bool ok = s.len > 0;
    for i32 i = 0; i < s.len; i++ {
        if !url_scheme_char(*(s.data + i)) { ok = false; }
    }
    if ok {
        str_buf b;
        str_buf_init(&b);
        url_lower_into(&b, s);
        // a special scheme cannot become a non-special one, or the reverse:
        // the authority would mean something different
        if url_special(str_buf_to_str(&b)) == url_special(url_slot(vm, o, "%sc")) {
            url_put(vm, o, "%sc", str_buf_to_str(&b));
        }
        str_buf_free(&b);
    }
    vm_pop(vm);
    return value_undefined();
}

private Value nat_url_get_username(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* o = url_this(thisv);
    return o == null ? value_undefined() : new_str(vm, url_slot(vm, o, "%us"));
}

private Value nat_url_set_username(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* o = url_this(thisv);
    if o == null { return value_undefined(); }
    Value sv = js_to_string_value(vm, arg_at(args, argc, 0));
    vm_push(vm, sv);
    str_buf b;
    str_buf_init(&b);
    url_pct_into(&b, sview(sv), PCT_USER);
    url_put(vm, o, "%us", str_buf_to_str(&b));
    str_buf_free(&b);
    vm_pop(vm);
    return value_undefined();
}

private Value nat_url_get_password(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* o = url_this(thisv);
    return o == null ? value_undefined() : new_str(vm, url_slot(vm, o, "%pw"));
}

private Value nat_url_set_password(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* o = url_this(thisv);
    if o == null { return value_undefined(); }
    Value sv = js_to_string_value(vm, arg_at(args, argc, 0));
    vm_push(vm, sv);
    str_buf b;
    str_buf_init(&b);
    url_pct_into(&b, sview(sv), PCT_USER);
    url_put(vm, o, "%pw", str_buf_to_str(&b));
    str_buf_free(&b);
    vm_pop(vm);
    return value_undefined();
}

private Value nat_url_get_hostname(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* o = url_this(thisv);
    return o == null ? value_undefined() : new_str(vm, url_slot(vm, o, "%ho"));
}

private Value nat_url_set_hostname(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* o = url_this(thisv);
    if o == null { return value_undefined(); }
    Value sv = js_to_string_value(vm, arg_at(args, argc, 0));
    vm_push(vm, sv);
    str s = sview(sv);
    if s.len > 0 {
        str_buf b;
        str_buf_init(&b);
        url_lower_into(&b, s);
        url_put(vm, o, "%ho", str_buf_to_str(&b));
        str_buf_free(&b);
    }
    vm_pop(vm);
    return value_undefined();
}

private Value nat_url_get_host(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* o = url_this(thisv);
    if o == null { return value_undefined(); }
    str_buf b;
    str_buf_init(&b);
    str_buf_add(&b, url_slot(vm, o, "%ho"));
    str port = url_eff_port(vm, o);
    if port.len > 0 { str_buf_add_byte(&b, cast(u8, ':')); str_buf_add(&b, port); }
    Value r = new_str(vm, str_buf_to_str(&b));
    str_buf_free(&b);
    return r;
}

private Value nat_url_set_host(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* o = url_this(thisv);
    if o == null { return value_undefined(); }
    Value sv = js_to_string_value(vm, arg_at(args, argc, 0));
    vm_push(vm, sv);
    str s = sview(sv);
    i32 colon = -1;
    for i32 i = 0; i < s.len; i++ { if *(s.data + i) == ':' { colon = i; } }
    str hostpart = s;
    str portpart;
    portpart.data = s.data;
    portpart.len = 0;
    if colon >= 0 {
        hostpart.len = colon;
        portpart.data = s.data + colon + 1;
        portpart.len = s.len - colon - 1;
    }
    if hostpart.len > 0 {
        str_buf b;
        str_buf_init(&b);
        url_lower_into(&b, hostpart);
        url_put(vm, o, "%ho", str_buf_to_str(&b));
        str_buf_free(&b);
        if colon >= 0 { url_put(vm, o, "%po", portpart); }
    }
    vm_pop(vm);
    return value_undefined();
}

private Value nat_url_get_port(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* o = url_this(thisv);
    return o == null ? value_undefined() : new_str(vm, url_eff_port(vm, o));
}

private Value nat_url_set_port(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* o = url_this(thisv);
    if o == null { return value_undefined(); }
    Value sv = js_to_string_value(vm, arg_at(args, argc, 0));
    vm_push(vm, sv);
    str s = sview(sv);
    bool digits = true;
    for i32 i = 0; i < s.len; i++ {
        u8 c = *(s.data + i);
        if c < '0' || c > '9' { digits = false; }
    }
    if digits { url_put(vm, o, "%po", s); }
    vm_pop(vm);
    return value_undefined();
}

private Value nat_url_get_pathname(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* o = url_this(thisv);
    return o == null ? value_undefined() : new_str(vm, url_slot(vm, o, "%pa"));
}

private Value nat_url_set_pathname(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* o = url_this(thisv);
    if o == null { return value_undefined(); }
    Value sv = js_to_string_value(vm, arg_at(args, argc, 0));
    vm_push(vm, sv);
    str s = sview(sv);
    str_buf pre;
    str_buf_init(&pre);
    // a path under an authority always starts at its root
    if url_flag(vm, o, "%au") && (s.len == 0 || *(s.data) != '/') {
        str_buf_add_byte(&pre, cast(u8, '/'));
    }
    str_buf_add(&pre, s);
    str_buf norm;
    str_buf_init(&norm);
    url_path_norm(&norm, str_buf_to_str(&pre));
    str_buf enc;
    str_buf_init(&enc);
    url_pct_into(&enc, str_buf_to_str(&norm), PCT_PATH);
    url_put(vm, o, "%pa", str_buf_to_str(&enc));
    str_buf_free(&enc);
    str_buf_free(&norm);
    str_buf_free(&pre);
    vm_pop(vm);
    return value_undefined();
}

private Value nat_url_get_search(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* o = url_this(thisv);
    if o == null { return value_undefined(); }
    str q = url_slot(vm, o, "%qy");
    // "?" on its own is not a query, so search reads empty even though href
    // keeps the character
    if !url_flag(vm, o, "%hq") || q.len == 0 { return new_str(vm, ""); }
    str_buf b;
    str_buf_init(&b);
    str_buf_add_byte(&b, cast(u8, '?'));
    str_buf_add(&b, q);
    Value r = new_str(vm, str_buf_to_str(&b));
    str_buf_free(&b);
    return r;
}

private Value nat_url_set_search(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* o = url_this(thisv);
    if o == null { return value_undefined(); }
    Value sv = js_to_string_value(vm, arg_at(args, argc, 0));
    vm_push(vm, sv);
    str s = sview(sv);
    if s.len > 0 && *(s.data) == '?' { s.data = s.data + 1; s.len = s.len - 1; }
    str_buf b;
    str_buf_init(&b);
    url_pct_into(&b, s, PCT_QUERY);
    url_put(vm, o, "%qy", str_buf_to_str(&b));
    url_put_flag(vm, o, "%hq", s.len > 0);
    str_buf_free(&b);
    url_refresh_params(vm, o);
    vm_pop(vm);
    return value_undefined();
}

private Value nat_url_get_hash(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* o = url_this(thisv);
    if o == null { return value_undefined(); }
    str f = url_slot(vm, o, "%fr");
    if !url_flag(vm, o, "%hf") || f.len == 0 { return new_str(vm, ""); }
    str_buf b;
    str_buf_init(&b);
    str_buf_add_byte(&b, cast(u8, '#'));
    str_buf_add(&b, f);
    Value r = new_str(vm, str_buf_to_str(&b));
    str_buf_free(&b);
    return r;
}

private Value nat_url_set_hash(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* o = url_this(thisv);
    if o == null { return value_undefined(); }
    Value sv = js_to_string_value(vm, arg_at(args, argc, 0));
    vm_push(vm, sv);
    str s = sview(sv);
    if s.len > 0 && *(s.data) == '#' { s.data = s.data + 1; s.len = s.len - 1; }
    str_buf b;
    str_buf_init(&b);
    url_pct_into(&b, s, PCT_FRAG);
    url_put(vm, o, "%fr", str_buf_to_str(&b));
    url_put_flag(vm, o, "%hf", s.len > 0);
    str_buf_free(&b);
    vm_pop(vm);
    return value_undefined();
}

private Value nat_url_get_origin(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* o = url_this(thisv);
    if o == null { return value_undefined(); }
    str scheme = url_slot(vm, o, "%sc");
    if !is_origin_scheme(scheme) { return new_str(vm, "null"); }
    str_buf b;
    str_buf_init(&b);
    str_buf_add(&b, scheme);
    str_buf_add(&b, "://");
    str_buf_add(&b, url_slot(vm, o, "%ho"));
    str port = url_eff_port(vm, o);
    if port.len > 0 { str_buf_add_byte(&b, cast(u8, ':')); str_buf_add(&b, port); }
    Value r = new_str(vm, str_buf_to_str(&b));
    str_buf_free(&b);
    return r;
}

private Value nat_url_get_href(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* o = url_this(thisv);
    if o == null { return value_undefined(); }
    str_buf b;
    str_buf_init(&b);
    url_href_into(vm, &b, o);
    Value r = new_str(vm, str_buf_to_str(&b));
    str_buf_free(&b);
    return r;
}

private Value nat_url_tostring(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return nat_url_get_href(vmp, callee, thisv, args, argc);
}

private str url_heapcopy(str_buf* out) {
    str v = str_buf_to_str(out);
    u8* d = alloc<u8>(v.len > 0 ? v.len : 1);
    if v.len > 0 { memcpy(d, v.data, v.len); }
    str r;
    r.data = d;
    r.len = v.len;
    return r;
}

// Leading and trailing C0-or-space are trimmed off an input URL, and any tab
// or newline anywhere inside it is dropped, before parsing sees it. Both are
// required: URLs routinely arrive wrapped across lines.
private str url_clean_input(str s) {
    i32 b = 0;
    i32 e = s.len;
    while b < e && *(s.data + b) <= 0x20 { b++; }
    while e > b && *(s.data + e - 1) <= 0x20 { e--; }
    str_buf out;
    str_buf_init(&out);
    for i32 i = b; i < e; i++ {
        u8 c = *(s.data + i);
        if c == 0x09 || c == 0x0a || c == 0x0d { continue; }
        str_buf_add_byte(&out, c);
    }
    str r = url_heapcopy(&out);
    str_buf_free(&out);
    return r;
}

// In a special scheme a backslash separates path segments just as a slash
// does, so it is folded before the path is split.
private str url_fold_backslash(str s) {
    str_buf out;
    str_buf_init(&out);
    for i32 i = 0; i < s.len; i++ {
        u8 c = *(s.data + i);
        str_buf_add_byte(&out, c == cast(u8, 92) ? cast(u8, '/') : c);
    }
    str r = url_heapcopy(&out);
    str_buf_free(&out);
    return r;
}

// True when the parse produced something usable: a special scheme other than
// file needs a host to be meaningful.
private bool url_parts_valid(UrlParts* p) {
    str_buf sb;
    str_buf_init(&sb);
    url_lower_into(&sb, p.scheme);
    str sc = str_buf_to_str(&sb);
    bool ok = !(is_origin_scheme(sc) && p.host.len == 0);
    str_buf_free(&sb);
    return ok;
}

// Resolves `input` (a non-absolute reference) against base `bp`; returns a
// heap-allocated absolute URL string (caller frees .data).
private str resolve_relative(VM* vm, str input, UrlParts* bp) {
    str_buf out;
    str_buf_init(&out);
    str port = bp.port;
    bool two = input.len >= 2 && *(input.data) == '/' && *(input.data + 1) == '/';
    if input.len == 0 {
        // an empty reference is the base without its fragment
        str_buf_add(&out, bp.scheme); str_buf_add(&out, "://");
        url_append_authority(&out, bp, port);
        str_buf_add(&out, bp.path);
        if bp.has_query { str_buf_add_byte(&out, cast(u8, '?')); str_buf_add(&out, bp.query); }
    } else if two {
        str_buf_add(&out, bp.scheme);
        str_buf_add_byte(&out, cast(u8, ':'));
        str_buf_add(&out, input);
    } else if input.len > 0 && *(input.data) == '/' {
        str_buf_add(&out, bp.scheme); str_buf_add(&out, "://");
        url_append_authority(&out, bp, port);
        str_buf_add(&out, input);
    } else if input.len > 0 && *(input.data) == '?' {
        str_buf_add(&out, bp.scheme); str_buf_add(&out, "://");
        url_append_authority(&out, bp, port);
        str_buf_add(&out, bp.path);
        str_buf_add(&out, input);
    } else if input.len > 0 && *(input.data) == '#' {
        str_buf_add(&out, bp.scheme); str_buf_add(&out, "://");
        url_append_authority(&out, bp, port);
        str_buf_add(&out, bp.path);
        if bp.has_query { str_buf_add_byte(&out, cast(u8, '?')); str_buf_add(&out, bp.query); }
        str_buf_add(&out, input);
    } else {
        str_buf_add(&out, bp.scheme); str_buf_add(&out, "://");
        url_append_authority(&out, bp, port);
        i32 lastslash = -1;
        for i32 k = 0; k < bp.path.len; k++ { if *(bp.path.data + k) == '/' { lastslash = k; } }
        str_buf cb;
        str_buf_init(&cb);
        if lastslash >= 0 { str seg; seg.data = bp.path.data; seg.len = lastslash + 1; str_buf_add(&cb, seg); }
        else { str_buf_add_byte(&cb, cast(u8, '/')); }
        i32 ip = 0;
        while ip < input.len && *(input.data + ip) != '?' && *(input.data + ip) != '#' { ip++; }
        str ipath;
        ipath.data = input.data;
        ipath.len = ip;
        str_buf_add(&cb, ipath);
        str_buf nb;
        str_buf_init(&nb);
        url_path_norm(&nb, str_buf_to_str(&cb));
        str_buf_add(&out, str_buf_to_str(&nb));
        if ip < input.len { str rest; rest.data = input.data + ip; rest.len = input.len - ip; str_buf_add(&out, rest); }
        str_buf_free(&cb);
        str_buf_free(&nb);
    }
    str r = url_heapcopy(&out);
    str_buf_free(&out);
    return r;
}

// Parses `input` (optionally against `base`) into `out`. `owned` receives a
// heap string the parts view into, which the caller must free. Returns 0 on
// success, 1 for a bad input, 2 for a bad base.
private i32 url_parse_pair(VM* vm, Value inputv, Value basev, UrlParts* out, str* owned) {
    owned.data = null;
    owned.len = 0;
    str cleaned = url_clean_input(sview(inputv));
    str folded = url_fold_backslash(cleaned);
    free(cleaned.data);
    if parse_absolute(folded, out) && url_parts_valid(out) {
        *owned = folded;
        return 0;
    }
    if value_is_undefined(basev) || value_is_null(basev) {
        free(folded.data);
        return 1;
    }
    Value basestr = js_to_string_value(vm, basev);
    vm_push(vm, basestr);
    str bclean = url_clean_input(sview(basestr));
    str bfold = url_fold_backslash(bclean);
    free(bclean.data);
    UrlParts bp;
    if !parse_absolute(bfold, &bp) || !url_parts_valid(&bp) {
        free(bfold.data);
        free(folded.data);
        vm_pop(vm);
        return 2;
    }
    str resolved = resolve_relative(vm, folded, &bp);
    free(bfold.data);
    free(folded.data);
    vm_pop(vm);
    if !parse_absolute(resolved, out) || !url_parts_valid(out) {
        free(resolved.data);
        return 1;
    }
    *owned = resolved;
    return 0;
}

private Value nat_url_ctor(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value inputv = js_to_string_value(vm, arg_at(args, argc, 0));
    vm_push(vm, inputv);
    UrlParts parts;
    str owned;
    i32 rc = url_parse_pair(vm, inputv, arg_at(args, argc, 1), &parts, &owned);
    if rc != 0 {
        vm_pop(vm);
        vm_throw_error(vm, ERR_TYPE, rc == 2 ? "Invalid base URL" : "Invalid URL");
        return value_undefined();
    }
    JsObject* o = build_url(vm, &parts);
    free(owned.data);
    vm_pop(vm);
    return value_cell(&o.head);
}

// Assigning href re-parses from scratch, so every other component follows.
private Value nat_url_set_href(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    JsObject* o = url_this(thisv);
    if o == null { return value_undefined(); }
    Value sv = js_to_string_value(vm, arg_at(args, argc, 0));
    vm_push(vm, sv);
    UrlParts parts;
    str owned;
    i32 rc = url_parse_pair(vm, sv, value_undefined(), &parts, &owned);
    if rc != 0 {
        vm_pop(vm);
        vm_throw_error(vm, ERR_TYPE, "Invalid URL");
        return value_undefined();
    }
    url_store(vm, o, &parts);
    free(owned.data);
    url_refresh_params(vm, o);
    vm_pop(vm);
    return value_undefined();
}

// URL.canParse: the same work as the constructor, reported instead of thrown.
private Value nat_url_canparse(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value inputv = js_to_string_value(vm, arg_at(args, argc, 0));
    vm_push(vm, inputv);
    UrlParts parts;
    str owned;
    i32 rc = url_parse_pair(vm, inputv, arg_at(args, argc, 1), &parts, &owned);
    if rc == 0 { free(owned.data); }
    vm_pop(vm);
    return value_bool(rc == 0);
}

// A getter/setter pair (non-enumerable, configurable), as the URL components
// need: reading one derives it from the slots, writing one updates them.
// A pair under a ready-made getter, and any key: the iterator prototype needs
// one under a symbol.
private void def_get_set_pair(VM* vm, JsObject* obj, u32 key, JsNative* getter, NativeFn setter) {
    JsNative* s = js_new_native(&vm.heap, setter, "set");
    vm_push(vm, value_cell(&s.head));
    JsAccessor* ac = js_new_accessor(&vm.heap);
    gc_barrier(&ac.head, value_cell(&getter.head));
    ac.get = value_cell(&getter.head);
    gc_barrier(&ac.head, value_cell(&s.head));
    ac.set = value_cell(&s.head);
    props_set_desc(&obj.props, key, value_cell(&ac.head), PROP_CONFIGURABLE);
    vm_pop(vm);
}

private void def_get_set(VM* vm, JsObject* obj, str name, NativeFn getter, NativeFn setter) {
    JsNative* g = js_new_native(&vm.heap, getter, name);
    vm_push(vm, value_cell(&g.head));
    JsNative* s = js_new_native(&vm.heap, setter, name);
    vm_push(vm, value_cell(&s.head));
    JsAccessor* ac = js_new_accessor(&vm.heap);
    gc_barrier(&ac.head, value_cell(&g.head));
    ac.get = value_cell(&g.head);
    gc_barrier(&ac.head, value_cell(&s.head));
    ac.set = value_cell(&s.head);
    props_set_desc(&obj.props, bi_atom(vm, name), value_cell(&ac.head), PROP_CONFIGURABLE);
    vm_pop(vm);
    vm_pop(vm);
}

private void url_install(VM* vm) {
    vm.url_proto = js_new_object(&vm.heap, vm.object_proto);
    JsNative* ctor = def_global_fn(vm, "URL", &nat_url_ctor);
    props_set_desc(&ctor.props, vm.atom_prototype, value_cell(&vm.url_proto.head), 0);
    link_ctor(vm, vm.url_proto, ctor);
    def_static(vm, ctor, "canParse", &nat_url_canparse);
    def_method(vm, vm.url_proto, "toString", &nat_url_tostring);
    def_method(vm, vm.url_proto, "toJSON", &nat_url_tostring);
    def_get_set(vm, vm.url_proto, "protocol", &nat_url_get_protocol, &nat_url_set_protocol);
    def_get_set(vm, vm.url_proto, "username", &nat_url_get_username, &nat_url_set_username);
    def_get_set(vm, vm.url_proto, "password", &nat_url_get_password, &nat_url_set_password);
    def_get_set(vm, vm.url_proto, "host", &nat_url_get_host, &nat_url_set_host);
    def_get_set(vm, vm.url_proto, "hostname", &nat_url_get_hostname, &nat_url_set_hostname);
    def_get_set(vm, vm.url_proto, "port", &nat_url_get_port, &nat_url_set_port);
    def_get_set(vm, vm.url_proto, "pathname", &nat_url_get_pathname, &nat_url_set_pathname);
    def_get_set(vm, vm.url_proto, "search", &nat_url_get_search, &nat_url_set_search);
    def_get_set(vm, vm.url_proto, "hash", &nat_url_get_hash, &nat_url_set_hash);
    def_get_set(vm, vm.url_proto, "href", &nat_url_get_href, &nat_url_set_href);
    def_accessor(vm, vm.url_proto, "origin", &nat_url_get_origin);
    def_accessor(vm, vm.url_proto, "searchParams", &nat_url_get_searchparams);
    def_tag(vm, vm.url_proto, "URL");
}

private void usp_install(VM* vm) {
    vm.usp_proto = js_new_object(&vm.heap, vm.object_proto);
    JsNative* ctor = def_global_fn(vm, "URLSearchParams", &nat_usp_ctor);
    props_set_desc(&ctor.props, vm.atom_prototype, value_cell(&vm.usp_proto.head), 0);
    link_ctor(vm, vm.usp_proto, ctor);
    def_method(vm, vm.usp_proto, "get", &nat_usp_get);
    def_method(vm, vm.usp_proto, "getAll", &nat_usp_getall);
    def_method(vm, vm.usp_proto, "has", &nat_usp_has);
    def_method(vm, vm.usp_proto, "set", &nat_usp_set);
    def_method(vm, vm.usp_proto, "append", &nat_usp_append);
    def_method(vm, vm.usp_proto, "delete", &nat_usp_delete);
    def_method(vm, vm.usp_proto, "toString", &nat_usp_tostring);
    def_method(vm, vm.usp_proto, "sort", &nat_usp_sort);
    def_tag(vm, vm.usp_proto, "URLSearchParams");
    def_method(vm, vm.usp_proto, "forEach", &nat_usp_foreach);
    def_method(vm, vm.usp_proto, "keys", &nat_usp_keys);
    def_method(vm, vm.usp_proto, "values", &nat_usp_values);
    def_method(vm, vm.usp_proto, "entries", &nat_usp_entries);
    JsNative* it = js_new_native(&vm.heap, &nat_usp_entries, "[Symbol.iterator]");
    props_set_desc(&vm.usp_proto.props, vm_sym_iterator_id(vm), value_cell(&it.head), METHOD_ATTRS);
    def_accessor(vm, vm.usp_proto, "size", &nat_usp_size);
}

// --- Proxy + Reflect --------------------------------------------------------

private Value nat_proxy_ctor(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value target = arg_at(args, argc, 0);
    Value handler = arg_at(args, argc, 1);
    if !value_is_object(target) && !value_is_callable(target) {
        vm_throw_error(vm, ERR_TYPE, "Cannot create proxy with a non-object as target");
        return value_undefined();
    }
    if !value_is_object(handler) {
        vm_throw_error(vm, ERR_TYPE, "Cannot create proxy with a non-object as handler");
        return value_undefined();
    }
    JsObject* proto = null;
    if value_is_object(target) { proto = value_as_object(target).proto; }
    JsProxy* p = js_new_proxy(&vm.heap, proto, target, handler);
    return value_cell(&p.head);
}

// revoke() marks its captured proxy revoked; every later operation throws.
private Value nat_proxy_revoke(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    Value pv = value_as_native(callee).env0;
    if value_is_object(pv) {
        JsObject* o = value_as_object(pv);
        if (o.obj_flags & OBJF_PROXY) != 0 { o.obj_flags = o.obj_flags | OBJF_PROXY_REVOKED; }
    }
    return value_undefined();
}

// Proxy.revocable(target, handler) -> { proxy, revoke }.
private Value nat_proxy_revocable(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value target = arg_at(args, argc, 0);
    Value handler = arg_at(args, argc, 1);
    if (!value_is_object(target) && !value_is_callable(target)) || !value_is_object(handler) {
        vm_throw_error(vm, ERR_TYPE, "Cannot create proxy with a non-object as target or handler");
        return value_undefined();
    }
    JsObject* proto = null;
    if value_is_object(target) { proto = value_as_object(target).proto; }
    JsProxy* p = js_new_proxy(&vm.heap, proto, target, handler);
    Value pv = value_cell(&p.head);
    i32 rm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, pv);
    JsNative* revoke = js_new_native(&vm.heap, &nat_proxy_revoke, "revoke");
    gc_barrier(&revoke.head, pv);
    revoke.env0 = pv;
    gc_root(&vm.heap, value_cell(&revoke.head));
    JsObject* result = js_new_object(&vm.heap, vm.object_proto);
    gc_root(&vm.heap, value_cell(&result.head));
    js_set_prop(result, bi_atom(vm, "proxy"), pv);
    js_set_prop(result, bi_atom(vm, "revoke"), value_cell(&revoke.head));
    gc_root_reset(&vm.heap, rm);
    return value_cell(&result.head);
}

// Reflect accepts any object-like receiver. Functions and natives are
// objects too: they carry their own property table and [[Prototype]], so
// they must not be rejected here.
private bool reflect_target(VM* vm, Value* args, i32 argc, str who, Value* out) {
    Value target = arg_at(args, argc, 0);
    if !value_is_object(target) && !value_is_function(target) && !value_is_native(target) {
        vm_throw_error(vm, ERR_TYPE, who);
        return false;
    }
    *out = target;
    return true;
}

// The receiver as a plain object, or null when it is a function/native.
private JsObject* reflect_obj(Value t) {
    return value_is_object(t) ? value_as_object(t) : null;
}

private Value nat_reflect_get(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value t;
    if !reflect_target(vm, args, argc, "Reflect.get called on non-object", &t) { return value_undefined(); }
    str sk;
    u32 a = reflect_key(vm, arg_at(args, argc, 1), &sk);
    Value out;
    ignore vm_get_prop_value(vm, t, a, &out);
    return out;
}

private Value nat_reflect_set(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value t;
    if !reflect_target(vm, args, argc, "Reflect.set called on non-object", &t) { return value_undefined(); }
    str sk;
    u32 a = reflect_key(vm, arg_at(args, argc, 1), &sk);
    bool ok = vm_set_prop_report(vm, t, a, arg_at(args, argc, 2));
    return value_bool(ok);
}

private Value nat_reflect_has(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value t;
    if !reflect_target(vm, args, argc, "Reflect.has called on non-object", &t) { return value_undefined(); }
    str sk;
    u32 a = reflect_key(vm, arg_at(args, argc, 1), &sk);
    JsObject* o = reflect_obj(t);
    if o == null { return value_bool(fn_has_prop(vm, t, a)); }
    bool r = (o.obj_flags & OBJF_PROXY) != 0 ? proxy_has(vm, cast(JsProxy*, o), a) : js_has_prop(o, a);
    return value_bool(r);
}

private Value nat_reflect_delete(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value t;
    if !reflect_target(vm, args, argc, "Reflect.deleteProperty called on non-object", &t) { return value_undefined(); }
    str sk;
    u32 a = reflect_key(vm, arg_at(args, argc, 1), &sk);
    // a non-configurable property answers false, and one the object never had
    // is deleted already
    return value_bool(vm_delete_prop_report(vm, t, a));
}

private Value nat_reflect_getprototypeof(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value t;
    if !reflect_target(vm, args, argc, "Reflect.getPrototypeOf called on non-object", &t) { return value_undefined(); }
    // shares Object.getPrototypeOf, which resolves a function's [[Prototype]]
    return nat_object_getproto(vmp, callee, thisv, args, argc);
}

private Value nat_reflect_setprototypeof(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value t;
    if !reflect_target(vm, args, argc, "Reflect.setPrototypeOf called on non-object", &t) { return value_undefined(); }
    return value_bool(set_proto_core(vmp, args, argc, true));
}

private Value nat_reflect_ownkeys(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value t;
    if !reflect_target(vm, args, argc, "Reflect.ownKeys called on non-object", &t) { return value_undefined(); }
    // for a proxy, the raw ownKeys trap result (strings + symbols); otherwise
    // every own key, non-enumerable included (unlike Object.keys)
    JsObject* o = reflect_obj(t);
    if o != null && (o.obj_flags & OBJF_PROXY) != 0 {
        return value_cell(&proxy_own_keys(vm, cast(JsProxy*, o)).head);
    }
    // string keys first, then symbol keys, as the spec orders them
    Value names = nat_object_getownnames(vmp, callee, thisv, args, argc);
    if vm.has_pending { return value_undefined(); }
    i32 rm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, names);
    Value syms = nat_object_getownsymbols(vmp, callee, thisv, args, argc);
    if vm.has_pending {
        gc_root_reset(&vm.heap, rm);
        return value_undefined();
    }
    gc_root(&vm.heap, syms);
    JsObject* na = value_as_object(names);
    JsObject* sa = value_as_object(syms);
    for i32 i = 0; i < sa.elen; i++ {
        js_array_set(na, na.elen, js_array_get(sa, i));
    }
    gc_root_reset(&vm.heap, rm);
    return names;
}

private Value nat_reflect_getownpropdesc(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    return nat_object_getownpropdesc(vmp, callee, thisv, args, argc);
}

private Value nat_reflect_defineproperty(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value t;
    if !reflect_target(vm, args, argc, "Reflect.defineProperty called on non-object", &t) { return value_undefined(); }
    return value_bool(define_property_core(vmp, args, argc, true));
}

// Elements of an array-like args list into a heap buffer (caller frees).
private i32 reflect_spread_args(VM* vm, Value listv, Value** out) {
    JsObject* a = null;
    if value_is_object(listv) { a = this_arraylike(vm, listv); }
    i32 n = a != null ? a.elen : 0;
    Value* av = alloc<Value>(n > 0 ? n : 1);
    for i32 i = 0; i < n; i++ { *(av + i) = js_array_get(a, i); }
    *out = av;
    return n;
}

private Value nat_reflect_apply(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value target = arg_at(args, argc, 0);
    if !value_is_callable(target) {
        vm_throw_error(vm, ERR_TYPE, "Reflect.apply target is not a function");
        return value_undefined();
    }
    Value thisArg = arg_at(args, argc, 1);
    Value* av;
    i32 n = reflect_spread_args(vm, arg_at(args, argc, 2), &av);
    Value r = vm_call_value(vm, target, thisArg, av, n);
    free(av);
    return r;
}

private Value nat_reflect_isextensible(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value ov = arg_at(args, argc, 0);
    if !value_is_object(ov) && value_fn_nonext(ov) == null {
        vm_throw_error(vm, ERR_TYPE, "Reflect.isExtensible called on non-object");
        return value_undefined();
    }
    return value_bool(is_extensible_of(vm, ov));
}

private Value nat_reflect_preventext(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value ov = arg_at(args, argc, 0);
    if !value_is_object(ov) && value_fn_nonext(ov) == null {
        vm_throw_error(vm, ERR_TYPE, "Reflect.preventExtensions called on non-object");
        return value_undefined();
    }
    return value_bool(prevent_extensions_of(vm, ov));
}

private Value nat_reflect_construct(void* vmp, Value callee, Value thisv, Value* args, i32 argc) {
    VM* vm = as_vm(vmp);
    Value target = arg_at(args, argc, 0);
    if !value_is_callable(target) {
        vm_throw_error(vm, ERR_TYPE, "Reflect.construct target is not a constructor");
        return value_undefined();
    }
    i32 rm = gc_root_mark(&vm.heap);
    JsObject* proto = vm.object_proto;
    Value pv;
    if vm_get_prop_value(vm, target, vm.atom_prototype, &pv) && value_is_object(pv) {
        proto = value_as_object(pv);
    }
    JsObject* inst = js_new_object(&vm.heap, proto);
    Value instv = value_cell(&inst.head);
    gc_root(&vm.heap, instv);
    Value* av;
    i32 n = reflect_spread_args(vm, arg_at(args, argc, 1), &av);
    // new.target is the explicit newTarget argument, or the target itself
    Value ntv = argc > 2 ? arg_at(args, argc, 2) : target;
    vm.pending_new_target = value_is_callable(ntv) ? ntv : target;
    Value res = vm_call_value(vm, target, instv, av, n);
    free(av);
    gc_root_reset(&vm.heap, rm);
    return value_is_reference(res) ? res : instv;
}

private void install_proxy_reflect(VM* vm) {
    JsNative* proxy_ctor = def_global_fn(vm, "Proxy", &nat_proxy_ctor);
    def_static(vm, proxy_ctor, "revocable", &nat_proxy_revocable);
    JsObject* reflect = js_new_object(&vm.heap, vm.object_proto);
    i32 rm = gc_root_mark(&vm.heap);
    gc_root(&vm.heap, value_cell(&reflect.head));   // keep alive across def_method allocs
    def_method(vm, reflect, "get", &nat_reflect_get);
    def_method(vm, reflect, "set", &nat_reflect_set);
    def_method(vm, reflect, "has", &nat_reflect_has);
    def_method(vm, reflect, "deleteProperty", &nat_reflect_delete);
    def_method(vm, reflect, "getPrototypeOf", &nat_reflect_getprototypeof);
    def_method(vm, reflect, "setPrototypeOf", &nat_reflect_setprototypeof);
    def_method(vm, reflect, "ownKeys", &nat_reflect_ownkeys);
    def_method(vm, reflect, "getOwnPropertyDescriptor", &nat_reflect_getownpropdesc);
    def_method(vm, reflect, "defineProperty", &nat_reflect_defineproperty);
    def_method(vm, reflect, "apply", &nat_reflect_apply);
    def_method(vm, reflect, "construct", &nat_reflect_construct);
    def_method(vm, reflect, "isExtensible", &nat_reflect_isextensible);
    def_method(vm, reflect, "preventExtensions", &nat_reflect_preventext);
    vm_set_global(vm, "Reflect", value_cell(&reflect.head));
    gc_root_reset(&vm.heap, rm);
}

void builtins_install(VM* vm) {
    crypto_install_csprng();
    // prototypes first; VM fields make them GC roots immediately
    vm.object_proto = js_new_object(&vm.heap, null);
    vm.array_proto = js_new_object(&vm.heap, vm.object_proto);
    vm.string_proto = js_new_object(&vm.heap, vm.object_proto);
    vm.number_proto = js_new_object(&vm.heap, vm.object_proto);
    vm.boolean_proto = js_new_object(&vm.heap, vm.object_proto);
    vm.function_proto = js_new_object(&vm.heap, vm.object_proto);
    vm.error_protos[ERR_ERROR] = js_new_object(&vm.heap, vm.object_proto);
    for i32 i = 1; i < ERR_KIND_COUNT; i++ {
        vm.error_protos[i] = js_new_object(&vm.heap, vm.error_protos[ERR_ERROR]);
    }

    // Object
    JsNative* object_ctor = def_global_fn(vm, "Object", &nat_object_ctor);
    props_set_desc(&object_ctor.props, vm.atom_prototype, value_cell(&vm.object_proto.head), 0);
    def_static(vm, object_ctor, "keys", &nat_object_keys);
    def_static(vm, object_ctor, "values", &nat_object_values);
    def_static(vm, object_ctor, "entries", &nat_object_entries);
    def_static(vm, object_ctor, "assign", &nat_object_assign);
    def_static(vm, object_ctor, "create", &nat_object_create);
    def_static(vm, object_ctor, "getPrototypeOf", &nat_object_getproto);
    def_static(vm, object_ctor, "setPrototypeOf", &nat_object_setproto);
    def_static(vm, object_ctor, "getOwnPropertyNames", &nat_object_getownnames);
    def_static(vm, object_ctor, "getOwnPropertySymbols", &nat_object_getownsymbols);
    def_static(vm, object_ctor, "fromEntries", &nat_object_fromentries);
    def_static(vm, object_ctor, "defineProperty", &nat_object_defineproperty);
    def_static(vm, object_ctor, "defineProperties", &nat_object_defineproperties);
    def_static(vm, object_ctor, "getOwnPropertyDescriptor", &nat_object_getownpropdesc);
    def_static(vm, object_ctor, "getOwnPropertyDescriptors", &nat_object_getownpropdescs);
    def_static(vm, object_ctor, "is", &nat_object_is);
    def_static(vm, object_ctor, "hasOwn", &nat_object_hasown);
    def_static(vm, object_ctor, "groupBy", &nat_object_groupby);
    def_static(vm, object_ctor, "freeze", &nat_object_freeze);
    def_static(vm, object_ctor, "isFrozen", &nat_object_isfrozen);
    def_static(vm, object_ctor, "seal", &nat_object_seal);
    def_static(vm, object_ctor, "isSealed", &nat_object_issealed);
    def_static(vm, object_ctor, "preventExtensions", &nat_object_preventext);
    def_static(vm, object_ctor, "isExtensible", &nat_object_isextensible);
    def_method(vm, vm.object_proto, "hasOwnProperty", &nat_has_own);
    def_method(vm, vm.object_proto, "propertyIsEnumerable", &nat_property_is_enumerable);
    def_method(vm, vm.object_proto, "isPrototypeOf", &nat_is_prototype_of);
    def_method(vm, vm.object_proto, "toString", &nat_object_tostring);
    def_method(vm, vm.object_proto, "valueOf", &nat_object_valueof);
    // Annex B, still relied on by shipped code
    def_method(vm, vm.object_proto, "__defineGetter__", &nat_define_getter);
    def_method(vm, vm.object_proto, "__defineSetter__", &nat_define_setter);
    def_method(vm, vm.object_proto, "__lookupGetter__", &nat_lookup_getter);
    def_method(vm, vm.object_proto, "__lookupSetter__", &nat_lookup_setter);
    {
        // __proto__: a get/set accessor, so it follows the prototype chain
        JsNative* pg = js_new_native(&vm.heap, &nat_proto_get, "__proto__");
        vm_push(vm, value_cell(&pg.head));
        JsNative* ps = js_new_native(&vm.heap, &nat_proto_set, "__proto__");
        vm_push(vm, value_cell(&ps.head));
        JsAccessor* pac = js_new_accessor(&vm.heap);
        gc_barrier(&pac.head, value_cell(&pg.head));
        pac.get = value_cell(&pg.head);
        gc_barrier(&pac.head, value_cell(&ps.head));
        pac.set = value_cell(&ps.head);
        props_set_desc(&vm.object_proto.props, bi_atom(vm, "__proto__"),
            value_cell(&pac.head), PROP_CONFIGURABLE);
        vm_pop(vm);
        vm_pop(vm);
    }

    // Array
    JsNative* array_ctor = def_global_fn(vm, "Array", &nat_array_ctor);
    props_set_desc(&array_ctor.props, vm.atom_prototype, value_cell(&vm.array_proto.head), 0);
    def_static(vm, array_ctor, "isArray", &nat_array_isarray);
    def_static(vm, array_ctor, "of", &nat_array_of);
    def_static(vm, array_ctor, "from", &nat_array_from);
    def_method(vm, vm.array_proto, "push", &nat_arr_push);
    def_method(vm, vm.array_proto, "pop", &nat_arr_pop);
    def_method(vm, vm.array_proto, "shift", &nat_arr_shift);
    def_method(vm, vm.array_proto, "unshift", &nat_arr_unshift);
    def_method(vm, vm.array_proto, "slice", &nat_arr_slice);
    def_method(vm, vm.array_proto, "splice", &nat_arr_splice);
    def_method(vm, vm.array_proto, "concat", &nat_arr_concat);
    def_method(vm, vm.array_proto, "join", &nat_arr_join);
    def_method(vm, vm.array_proto, "indexOf", &nat_arr_indexof);
    def_method(vm, vm.array_proto, "includes", &nat_arr_includes);
    def_method(vm, vm.array_proto, "map", &nat_arr_map);
    def_method(vm, vm.array_proto, "filter", &nat_arr_filter);
    def_method(vm, vm.array_proto, "forEach", &nat_arr_foreach);
    def_method(vm, vm.array_proto, "reduce", &nat_arr_reduce);
    def_method(vm, vm.array_proto, "reduceRight", &nat_arr_reduceright);
    def_method(vm, vm.array_proto, "some", &nat_arr_some);
    def_method(vm, vm.array_proto, "every", &nat_arr_every);
    def_method(vm, vm.array_proto, "find", &nat_arr_find);
    def_method(vm, vm.array_proto, "findIndex", &nat_arr_findindex);
    def_method(vm, vm.array_proto, "findLast", &nat_arr_findlast);
    def_method(vm, vm.array_proto, "findLastIndex", &nat_arr_findlastindex);
    def_method(vm, vm.array_proto, "at", &nat_arr_at);
    def_method(vm, vm.array_proto, "flat", &nat_arr_flat);
    def_method(vm, vm.array_proto, "flatMap", &nat_arr_flatmap);
    def_method(vm, vm.array_proto, "reverse", &nat_arr_reverse);
    def_method(vm, vm.array_proto, "sort", &nat_arr_sort);
    def_method(vm, vm.array_proto, "fill", &nat_arr_fill);
    def_method(vm, vm.array_proto, "toString", &nat_arr_join);
    def_method(vm, vm.array_proto, "copyWithin", &nat_arr_copywithin);
    def_method(vm, vm.array_proto, "lastIndexOf", &nat_arr_lastindexof);
    def_method(vm, vm.array_proto, "toSorted", &nat_arr_tosorted);
    def_method(vm, vm.array_proto, "toSpliced", &nat_arr_tospliced);
    def_method(vm, vm.array_proto, "toReversed", &nat_arr_toreversed);
    def_method(vm, vm.array_proto, "with", &nat_arr_with);
    def_method(vm, vm.array_proto, "values", &nat_arr_values);
    def_method(vm, vm.array_proto, "keys", &nat_arr_keys);
    def_method(vm, vm.array_proto, "entries", &nat_arr_entries);

    // Array.prototype[Symbol.unscopables]: the methods added after the third
    // edition, which a `with` body resolves to the enclosing scope instead --
    // old code written against an array's own `values` or `keys` keeps working.
    JsObject* unsc = js_new_object(&vm.heap, null);
    u8 data = PROP_WRITABLE | PROP_ENUMERABLE | PROP_CONFIGURABLE;
    props_set_desc(&unsc.props, bi_atom(vm, "at"), value_bool(true), data);
    props_set_desc(&unsc.props, bi_atom(vm, "copyWithin"), value_bool(true), data);
    props_set_desc(&unsc.props, bi_atom(vm, "entries"), value_bool(true), data);
    props_set_desc(&unsc.props, bi_atom(vm, "fill"), value_bool(true), data);
    props_set_desc(&unsc.props, bi_atom(vm, "find"), value_bool(true), data);
    props_set_desc(&unsc.props, bi_atom(vm, "findIndex"), value_bool(true), data);
    props_set_desc(&unsc.props, bi_atom(vm, "findLast"), value_bool(true), data);
    props_set_desc(&unsc.props, bi_atom(vm, "findLastIndex"), value_bool(true), data);
    props_set_desc(&unsc.props, bi_atom(vm, "flat"), value_bool(true), data);
    props_set_desc(&unsc.props, bi_atom(vm, "flatMap"), value_bool(true), data);
    props_set_desc(&unsc.props, bi_atom(vm, "includes"), value_bool(true), data);
    props_set_desc(&unsc.props, bi_atom(vm, "keys"), value_bool(true), data);
    props_set_desc(&unsc.props, bi_atom(vm, "toReversed"), value_bool(true), data);
    props_set_desc(&unsc.props, bi_atom(vm, "toSorted"), value_bool(true), data);
    props_set_desc(&unsc.props, bi_atom(vm, "toSpliced"), value_bool(true), data);
    props_set_desc(&unsc.props, bi_atom(vm, "values"), value_bool(true), data);
    props_set_desc(&vm.array_proto.props, vm.sym_unscopables_id,
        value_cell(&unsc.head), PROP_CONFIGURABLE);

    // String
    JsNative* string_ctor = def_global_fn(vm, "String", &nat_string_ctor);
    props_set_desc(&string_ctor.props, vm.atom_prototype, value_cell(&vm.string_proto.head), 0);
    def_static(vm, string_ctor, "fromCharCode", &nat_string_fromcharcode);
    def_static(vm, string_ctor, "fromCodePoint", &nat_string_fromcodepoint);
    def_static(vm, string_ctor, "raw", &nat_string_raw);
    def_method(vm, vm.string_proto, "charAt", &nat_str_charat);
    def_method(vm, vm.string_proto, "charCodeAt", &nat_str_charcodeat);
    def_method(vm, vm.string_proto, "codePointAt", &nat_str_codepointat);
    def_method(vm, vm.string_proto, "indexOf", &nat_str_indexof);
    def_method(vm, vm.string_proto, "lastIndexOf", &nat_str_lastindexof);
    def_method(vm, vm.string_proto, "includes", &nat_str_includes);
    def_method(vm, vm.string_proto, "startsWith", &nat_str_startswith);
    def_method(vm, vm.string_proto, "endsWith", &nat_str_endswith);
    def_method(vm, vm.string_proto, "slice", &nat_str_slice);
    def_method(vm, vm.string_proto, "substring", &nat_str_substring);
    def_method(vm, vm.string_proto, "toUpperCase", &nat_str_toupper);
    def_method(vm, vm.string_proto, "toLowerCase", &nat_str_tolower);
    def_method(vm, vm.string_proto, "trim", &nat_str_trim);
    def_method(vm, vm.string_proto, "split", &nat_str_split);
    def_method(vm, vm.string_proto, "repeat", &nat_str_repeat);
    def_method(vm, vm.string_proto, "padStart", &nat_str_padstart);
    def_method(vm, vm.string_proto, "padEnd", &nat_str_padend);
    def_method(vm, vm.string_proto, "replace", &nat_str_replace_x);
    def_method(vm, vm.string_proto, "replaceAll", &nat_str_replaceall_x);
    def_method(vm, vm.string_proto, "toString", &nat_str_tostring);
    def_method(vm, vm.string_proto, "valueOf", &nat_str_tostring);
    def_method(vm, vm.string_proto, "at", &nat_str_at);
    def_method(vm, vm.string_proto, "concat", &nat_str_concat);
    def_method(vm, vm.string_proto, "trimStart", &nat_str_trimstart);
    def_method(vm, vm.string_proto, "trimEnd", &nat_str_trimend);
    def_method(vm, vm.string_proto, "substr", &nat_str_substr);
    def_method(vm, vm.string_proto, "localeCompare", &nat_str_localecompare);
    def_method(vm, vm.string_proto, "normalize", &nat_str_normalize);
    def_method(vm, vm.string_proto, "isWellFormed", &nat_str_iswellformed);
    def_method(vm, vm.string_proto, "toWellFormed", &nat_str_towellformed);
    def_method(vm, vm.string_proto, "toLocaleUpperCase", &nat_str_toupper);
    def_method(vm, vm.string_proto, "toLocaleLowerCase", &nat_str_tolower);
    def_method(vm, vm.string_proto, "split", &nat_str_split_x);
    def_method(vm, vm.string_proto, "match", &nat_str_match);
    def_method(vm, vm.string_proto, "matchAll", &nat_str_matchall);
    def_method(vm, vm.string_proto, "search", &nat_str_search);

    // Number / Boolean
    JsNative* number_ctor = def_global_fn(vm, "Number", &nat_number_ctor);
    props_set_desc(&number_ctor.props, vm.atom_prototype, value_cell(&vm.number_proto.head), 0);
    def_static(vm, number_ctor, "isInteger", &nat_num_isinteger);
    def_static(vm, number_ctor, "isFinite", &nat_num_isfinite);
    def_static(vm, number_ctor, "isSafeInteger", &nat_num_issafeinteger);
    def_static(vm, number_ctor, "isNaN", &nat_num_isnan);
    // Numeric constants: spec attributes are all off (non-writable,
    // non-enumerable, non-configurable). MIN_VALUE is the smallest
    // positive denormal double.
    num_const(vm, number_ctor, "MAX_VALUE", 1.7976931348623157e+308);
    num_const(vm, number_ctor, "MIN_VALUE", 5.0e-324);
    num_const(vm, number_ctor, "MAX_SAFE_INTEGER", 9007199254740991.0);
    num_const(vm, number_ctor, "MIN_SAFE_INTEGER", -9007199254740991.0);
    num_const(vm, number_ctor, "EPSILON", 2.220446049250313e-16);
    num_const(vm, number_ctor, "POSITIVE_INFINITY", 1.0e308 * 10.0);
    num_const(vm, number_ctor, "NEGATIVE_INFINITY", -1.0e308 * 10.0);
    num_const(vm, number_ctor, "NaN", 0.0 / 0.0);
    def_method(vm, vm.number_proto, "toFixed", &nat_num_tofixed);
    def_method(vm, vm.number_proto, "toString", &nat_num_tostring);
    def_method(vm, vm.number_proto, "toExponential", &nat_num_toexponential);
    def_method(vm, vm.number_proto, "toPrecision", &nat_num_toprecision);
    def_method(vm, vm.number_proto, "toLocaleString", &nat_num_tolocalestring);
    def_method(vm, vm.number_proto, "valueOf", &nat_num_valueof);

    JsNative* boolean_ctor = def_global_fn(vm, "Boolean", &nat_boolean_ctor);
    props_set_desc(&boolean_ctor.props, vm.atom_prototype, value_cell(&vm.boolean_proto.head), 0);
    def_method(vm, vm.boolean_proto, "valueOf", &nat_bool_valueof);
    def_method(vm, vm.boolean_proto, "toString", &nat_bool_tostring);

    // Math
    JsObject* math_obj = js_new_object(&vm.heap, vm.object_proto);
    vm_set_global(vm, "Math", value_cell(&math_obj.head));
    def_tag(vm, math_obj, "Math");
    def_value(vm, math_obj, "PI", value_number(PI));
    def_value(vm, math_obj, "E", value_number(E));
    def_method(vm, math_obj, "floor", &nat_math_floor);
    def_method(vm, math_obj, "ceil", &nat_math_ceil);
    def_method(vm, math_obj, "round", &nat_math_round);
    def_method(vm, math_obj, "trunc", &nat_math_trunc);
    def_method(vm, math_obj, "abs", &nat_math_abs);
    def_method(vm, math_obj, "sign", &nat_math_sign);
    def_method(vm, math_obj, "sqrt", &nat_math_sqrt);
    def_method(vm, math_obj, "cbrt", &nat_math_cbrt);
    def_method(vm, math_obj, "pow", &nat_math_pow);
    def_method(vm, math_obj, "exp", &nat_math_exp);
    def_method(vm, math_obj, "log", &nat_math_log);
    def_method(vm, math_obj, "log2", &nat_math_log2);
    def_method(vm, math_obj, "log10", &nat_math_log10);
    def_method(vm, math_obj, "sin", &nat_math_sin);
    def_method(vm, math_obj, "cos", &nat_math_cos);
    def_method(vm, math_obj, "tan", &nat_math_tan);
    def_method(vm, math_obj, "asin", &nat_math_asin);
    def_method(vm, math_obj, "acos", &nat_math_acos);
    def_method(vm, math_obj, "atan", &nat_math_atan);
    def_method(vm, math_obj, "atan2", &nat_math_atan2);
    def_method(vm, math_obj, "hypot", &nat_math_hypot);
    def_method(vm, math_obj, "sinh", &nat_math_sinh);
    def_method(vm, math_obj, "cosh", &nat_math_cosh);
    def_method(vm, math_obj, "tanh", &nat_math_tanh);
    def_method(vm, math_obj, "asinh", &nat_math_asinh);
    def_method(vm, math_obj, "acosh", &nat_math_acosh);
    def_method(vm, math_obj, "atanh", &nat_math_atanh);
    def_method(vm, math_obj, "log1p", &nat_math_log1p);
    def_method(vm, math_obj, "expm1", &nat_math_expm1);
    def_method(vm, math_obj, "fround", &nat_math_fround);
    def_method(vm, math_obj, "imul", &nat_math_imul);
    def_method(vm, math_obj, "clz32", &nat_math_clz32);
    def_method(vm, math_obj, "min", &nat_math_min);
    def_method(vm, math_obj, "max", &nat_math_max);
    def_method(vm, math_obj, "random", &nat_math_random);
    def_value(vm, math_obj, "LN2", value_number(0.6931471805599453));
    def_value(vm, math_obj, "LN10", value_number(2.302585092994046));
    def_value(vm, math_obj, "LOG2E", value_number(1.4426950408889634));
    def_value(vm, math_obj, "LOG10E", value_number(0.4342944819032518));
    def_value(vm, math_obj, "SQRT2", value_number(1.4142135623730951));
    def_value(vm, math_obj, "SQRT1_2", value_number(0.7071067811865476));

    // JSON
    JsObject* json_obj = js_new_object(&vm.heap, vm.object_proto);
    vm_set_global(vm, "JSON", value_cell(&json_obj.head));
    def_tag(vm, json_obj, "JSON");
    def_method(vm, json_obj, "stringify", &nat_json_stringify);
    def_method(vm, json_obj, "parse", &nat_json_parse);

    // Function constructor + Function.prototype
    JsNative* function_ctor = def_global_fn(vm, "Function", &nat_function_ctor);
    props_set_desc(&function_ctor.props, vm.atom_prototype, value_cell(&vm.function_proto.head), 0);
    link_ctor(vm, vm.function_proto, function_ctor);
    // what a function reads for name and length once its own are deleted
    props_set_desc(&vm.function_proto.props, vm.atom_length, value_int(0), PROP_CONFIGURABLE);
    props_set_desc(&vm.function_proto.props, vm.atom_name, new_str(vm, ""), PROP_CONFIGURABLE);
    def_method(vm, vm.function_proto, "toString", &nat_fn_tostring);
    def_method(vm, vm.function_proto, "call", &nat_fn_call);
    def_method(vm, vm.function_proto, "apply", &nat_fn_apply);
    def_method(vm, vm.function_proto, "bind", &nat_fn_bind);

    // Errors
    JsNative* err_ctor = def_global_fn(vm, "Error", &nat_error_ctor);
    props_set_desc(&err_ctor.props, vm.atom_prototype, value_cell(&vm.error_protos[ERR_ERROR].head), 0);
    def_static(vm, err_ctor, "captureStackTrace", &nat_error_capture_stack);
    // stackTraceLimit reads and writes the VM's own limit, so building a
    // stack never has to look a property up
    JsNative* lim_get = js_new_native(&vm.heap, &nat_error_limit_get, "stackTraceLimit");
    vm_push(vm, value_cell(&lim_get.head));
    JsNative* lim_set = js_new_native(&vm.heap, &nat_error_limit_set, "stackTraceLimit");
    vm_push(vm, value_cell(&lim_set.head));
    JsAccessor* lim_ac = js_new_accessor(&vm.heap);
    gc_barrier(&lim_ac.head, value_cell(&lim_get.head));
    lim_ac.get = value_cell(&lim_get.head);
    gc_barrier(&lim_ac.head, value_cell(&lim_set.head));
    lim_ac.set = value_cell(&lim_set.head);
    props_set_desc(&err_ctor.props, bi_atom(vm, "stackTraceLimit"), value_cell(&lim_ac.head),
        PROP_WRITABLE | PROP_CONFIGURABLE);
    vm_pop(vm);
    vm_pop(vm);
    JsNative* te_ctor = def_global_fn(vm, "TypeError", &nat_typeerror_ctor);
    props_set_desc(&te_ctor.props, vm.atom_prototype, value_cell(&vm.error_protos[ERR_TYPE].head), 0);
    JsNative* re_ctor = def_global_fn(vm, "RangeError", &nat_rangeerror_ctor);
    props_set_desc(&re_ctor.props, vm.atom_prototype, value_cell(&vm.error_protos[ERR_RANGE].head), 0);
    JsNative* fe_ctor = def_global_fn(vm, "ReferenceError", &nat_referror_ctor);
    props_set_desc(&fe_ctor.props, vm.atom_prototype, value_cell(&vm.error_protos[ERR_REF].head), 0);
    JsNative* se_ctor = def_global_fn(vm, "SyntaxError", &nat_syntaxerror_ctor);
    props_set_desc(&se_ctor.props, vm.atom_prototype, value_cell(&vm.error_protos[ERR_SYNTAX].head), 0);
    JsNative* ee_ctor = def_global_fn(vm, "EvalError", &nat_evalerror_ctor);
    props_set_desc(&ee_ctor.props, vm.atom_prototype, value_cell(&vm.error_protos[ERR_EVAL].head), 0);
    JsNative* ue_ctor = def_global_fn(vm, "URIError", &nat_urierror_ctor);
    props_set_desc(&ue_ctor.props, vm.atom_prototype, value_cell(&vm.error_protos[ERR_URI].head), 0);
    JsNative* ae_ctor = def_global_fn(vm, "AggregateError", &nat_aggregateerror_ctor);
    props_set_desc(&ae_ctor.props, vm.atom_prototype, value_cell(&vm.error_protos[ERR_AGGREGATE].head), 0);
    link_ctor(vm, vm.error_protos[ERR_AGGREGATE], ae_ctor);
    // each error prototype points back at its own constructor, so
    // `err.constructor` names the specific type rather than plain Error
    link_ctor(vm, vm.error_protos[ERR_ERROR], err_ctor);
    link_ctor(vm, vm.error_protos[ERR_TYPE], te_ctor);
    link_ctor(vm, vm.error_protos[ERR_RANGE], re_ctor);
    link_ctor(vm, vm.error_protos[ERR_REF], fe_ctor);
    link_ctor(vm, vm.error_protos[ERR_SYNTAX], se_ctor);
    link_ctor(vm, vm.error_protos[ERR_EVAL], ee_ctor);
    link_ctor(vm, vm.error_protos[ERR_URI], ue_ctor);
    for i32 i = 0; i < ERR_KIND_COUNT; i++ {
        JsObject* ep = vm.error_protos[i];
        // name and message live on the prototype and are not enumerated
        Value nm = new_str(vm, vm_error_kind_name(i));
        props_set_desc(&ep.props, vm.atom_name, nm, PROP_WRITABLE | PROP_CONFIGURABLE);
        Value em = new_str(vm, "");
        props_set_desc(&ep.props, vm.atom_message, em, PROP_WRITABLE | PROP_CONFIGURABLE);
        def_method(vm, ep, "toString", &nat_error_tostring);
    }

    // the `arguments` object builder (called from the VM's call sites)
    vm_set_arguments_builder(vm, &build_arguments_object);

    install_proxy_reflect(vm);

    // globals
    ignore def_global_fn(vm, "structuredClone", &nat_structured_clone);
    ignore def_global_fn(vm, "encodeURIComponent", &nat_encode_uri_comp);
    ignore def_global_fn(vm, "encodeURI", &nat_encode_uri);
    ignore def_global_fn(vm, "escape", &nat_escape);
    ignore def_global_fn(vm, "unescape", &nat_unescape);
    ignore def_global_fn(vm, "decodeURIComponent", &nat_decode_uri_comp);
    ignore def_global_fn(vm, "decodeURI", &nat_decode_uri);
    // Number.parseInt and the global parseInt are the same function object,
    // as are the parseFloat pair
    JsNative* g_pi = def_global_fn(vm, "parseInt", &nat_parseint);
    props_set_desc(&number_ctor.props, bi_atom(vm, "parseInt"), value_cell(&g_pi.head), METHOD_ATTRS);
    JsNative* g_pf = def_global_fn(vm, "parseFloat", &nat_parsefloat);
    props_set_desc(&number_ctor.props, bi_atom(vm, "parseFloat"), value_cell(&g_pf.head), METHOD_ATTRS);
    ignore def_global_fn(vm, "isNaN", &nat_global_isnan);
    ignore def_global_fn(vm, "isFinite", &nat_global_isfinite);

    // Symbol
    JsNative* symbol_ctor = def_global_fn(vm, "Symbol", &nat_symbol_ctor);
    // util.inspect.custom, registered up front: inspect lives in the VM and
    // needs the key whether or not the util module was ever loaded
    Value icname_v = new_str(vm, "nodejs.util.inspect.custom");
    vm_push(vm, icname_v);
    Value[1] icka = { icname_v };
    Value ic = nat_symbol_for(cast(void*, vm), value_undefined(), value_undefined(), &icka[0], 1);
    vm_pop(vm);
    vm_push(vm, ic);
    str icname;
    vm.sym_inspect_custom = reflect_key(vm, ic, &icname);
    vm_pop(vm);
    props_set(&symbol_ctor.props, bi_atom(vm, "iterator"), vm.sym_iterator);
    props_set(&symbol_ctor.props, bi_atom(vm, "toPrimitive"), vm.sym_to_primitive);
    props_set(&symbol_ctor.props, bi_atom(vm, "asyncIterator"), vm.sym_async_iterator);
    props_set(&symbol_ctor.props, bi_atom(vm, "toStringTag"), vm.sym_to_string_tag);
    props_set(&symbol_ctor.props, bi_atom(vm, "hasInstance"), vm.sym_has_instance);
    props_set(&symbol_ctor.props, bi_atom(vm, "unscopables"), vm.sym_unscopables);
    def_static(vm, symbol_ctor, "for", &nat_symbol_for);
    def_static(vm, symbol_ctor, "keyFor", &nat_symbol_key_for);
    vm.symbol_proto = js_new_object(&vm.heap, vm.object_proto);
    props_set_desc(&symbol_ctor.props, vm.atom_prototype, value_cell(&vm.symbol_proto.head), 0);
    def_method(vm, vm.symbol_proto, "toString", &nat_symbol_tostring);
    def_method(vm, vm.symbol_proto, "valueOf", &nat_symbol_valueof);
    def_accessor(vm, vm.symbol_proto, "description", &nat_symbol_description);
    def_tag(vm, vm.symbol_proto, "Symbol");
    link_ctor(vm, vm.symbol_proto, symbol_ctor);

    // BigInt
    JsNative* bigint_ctor = def_global_fn(vm, "BigInt", &nat_bigint_ctor);
    vm.bigint_proto = js_new_object(&vm.heap, vm.object_proto);
    props_set_desc(&bigint_ctor.props, vm.atom_prototype, value_cell(&vm.bigint_proto.head), 0);
    def_method(vm, vm.bigint_proto, "toString", &nat_bigint_tostring);
    def_method(vm, vm.bigint_proto, "valueOf", &nat_bigint_valueof);
    def_method(vm, vm.bigint_proto, "toLocaleString", &nat_bigint_tostring);
    link_ctor(vm, vm.bigint_proto, bigint_ctor);

    // Array/String iterators via Symbol.iterator. Array.prototype[Symbol.iterator]
    // and Array.prototype.values are one and the same function object.
    u32 iter_id = vm_sym_iterator_id(vm);
    JsNative* arr_it = js_new_native(&vm.heap, &nat_arr_symiter, "values");
    vm.array_values = value_cell(&arr_it.head);
    js_set_prop(vm.array_proto, iter_id, value_cell(&arr_it.head));
    props_set_desc(&vm.array_proto.props, bi_atom(vm, "values"), value_cell(&arr_it.head), METHOD_ATTRS);
    JsNative* str_it = js_new_native(&vm.heap, &nat_arr_symiter, "[Symbol.iterator]");
    js_set_prop(vm.string_proto, iter_id, value_cell(&str_it.head));

    // Iterator.prototype, which every iterator below inherits
    vm.iterator_proto = js_new_object(&vm.heap, vm.object_proto);
    JsNative* iter_ctor = def_global_fn(vm, "Iterator", &nat_iterator_ctor);
    props_set_desc(&iter_ctor.props, vm.atom_prototype, value_cell(&vm.iterator_proto.head), 0);
    def_static(vm, iter_ctor, "from", &nat_iterator_from);
    def_method(vm, vm.iterator_proto, "map", &nat_iter_map);
    def_method(vm, vm.iterator_proto, "filter", &nat_iter_filter);
    def_method(vm, vm.iterator_proto, "take", &nat_iter_take);
    def_method(vm, vm.iterator_proto, "drop", &nat_iter_drop);
    def_method(vm, vm.iterator_proto, "flatMap", &nat_iter_flatmap);
    def_method(vm, vm.iterator_proto, "reduce", &nat_iter_reduce);
    def_method(vm, vm.iterator_proto, "toArray", &nat_iter_toarray);
    def_method(vm, vm.iterator_proto, "forEach", &nat_iter_foreach);
    def_method(vm, vm.iterator_proto, "some", &nat_iter_some);
    def_method(vm, vm.iterator_proto, "every", &nat_iter_every);
    def_method(vm, vm.iterator_proto, "find", &nat_iter_find);
    JsNative* it_si = js_new_native(&vm.heap, &nat_return_this, "[Symbol.iterator]");
    props_set_desc(&vm.iterator_proto.props, iter_id, value_cell(&it_si.head), METHOD_ATTRS);
    JsNative* it_cg = js_new_native(&vm.heap, &nat_iter_ctor_get, "constructor");
    gc_barrier(&it_cg.head, value_cell(&iter_ctor.head));
    it_cg.env0 = value_cell(&iter_ctor.head);
    vm_push(vm, value_cell(&it_cg.head));
    def_get_set_pair(vm, vm.iterator_proto, bi_atom(vm, "constructor"), it_cg, &nat_iter_ctor_set);
    vm_pop(vm);
    JsNative* it_tg = js_new_native(&vm.heap, &nat_iter_tag_get, "[Symbol.toStringTag]");
    vm_push(vm, value_cell(&it_tg.head));
    def_get_set_pair(vm, vm.iterator_proto, vm_sym_to_string_tag_id(vm), it_tg, &nat_iter_tag_set);
    vm_pop(vm);

    str[5] kind_tags = { "Array Iterator", "Map Iterator", "Set Iterator", "String Iterator", "RegExp String Iterator" };
    for i32 k = 0; k < 5; k++ {
        vm.iter_kind_protos[k] = js_new_object(&vm.heap, vm.iterator_proto);
        def_tag(vm, vm.iter_kind_protos[k], kind_tags[k]);
    }

    // What map/filter/take/drop/flatMap return
    vm.iter_helper_proto = js_new_object(&vm.heap, vm.iterator_proto);
    def_tag(vm, vm.iter_helper_proto, "Iterator Helper");
    def_method(vm, vm.iter_helper_proto, "next", &nat_ih_next);
    def_method(vm, vm.iter_helper_proto, "return", &nat_ih_return);

    // Generator.prototype
    vm.generator_proto = js_new_object(&vm.heap, vm.iterator_proto);
    def_tag(vm, vm.generator_proto, "Generator");
    def_method(vm, vm.generator_proto, "next", &nat_gen_next);
    def_method(vm, vm.generator_proto, "return", &nat_gen_return);
    def_method(vm, vm.generator_proto, "throw", &nat_gen_throw);
    JsNative* gen_it = js_new_native(&vm.heap, &nat_gen_symiter, "[Symbol.iterator]");
    js_set_prop(vm.generator_proto, iter_id, value_cell(&gen_it.head));

    // AsyncGenerator.prototype. Its methods hand back promises, and it
    // carries Symbol.asyncIterator instead of Symbol.iterator, so a plain
    // for-of over one is a TypeError rather than a silent sync walk.
    vm.async_generator_proto = js_new_object(&vm.heap, vm.object_proto);
    def_tag(vm, vm.async_generator_proto, "AsyncGenerator");
    def_method(vm, vm.async_generator_proto, "next", &nat_agen_next);
    def_method(vm, vm.async_generator_proto, "return", &nat_agen_return);
    def_method(vm, vm.async_generator_proto, "throw", &nat_agen_throw);
    JsNative* agen_it = js_new_native(&vm.heap, &nat_gen_symiter, "[Symbol.asyncIterator]");
    js_set_prop(vm.async_generator_proto, vm_sym_async_iterator_id(vm), value_cell(&agen_it.head));

    // Promise
    vm.promise_proto = js_new_object(&vm.heap, vm.object_proto);
    def_tag(vm, vm.promise_proto, "Promise");
    JsNative* promise_ctor = def_global_fn(vm, "Promise", &nat_promise_ctor);
    props_set_desc(&promise_ctor.props, vm.atom_prototype, value_cell(&vm.promise_proto.head), 0);
    def_static(vm, promise_ctor, "resolve", &nat_promise_resolve);
    def_static(vm, promise_ctor, "reject", &nat_promise_reject);
    def_static(vm, promise_ctor, "all", &nat_promise_all);
    def_static(vm, promise_ctor, "allSettled", &nat_promise_allsettled);
    def_static(vm, promise_ctor, "any", &nat_promise_any);
    def_static(vm, promise_ctor, "race", &nat_promise_race);
    def_static(vm, promise_ctor, "withResolvers", &nat_promise_withresolvers);
    def_method(vm, vm.promise_proto, "then", &nat_promise_then);
    def_method(vm, vm.promise_proto, "catch", &nat_promise_catch);
    def_method(vm, vm.promise_proto, "finally", &nat_promise_finally);

    // Map
    vm.map_proto = js_new_object(&vm.heap, vm.object_proto);
    def_tag(vm, vm.map_proto, "Map");
    JsNative* map_ctor = def_global_fn(vm, "Map", &nat_map_ctor);
    def_static(vm, map_ctor, "groupBy", &nat_map_groupby);
    props_set_desc(&map_ctor.props, vm.atom_prototype, value_cell(&vm.map_proto.head), 0);
    def_method(vm, vm.map_proto, "set", &nat_map_set);
    def_method(vm, vm.map_proto, "get", &nat_map_get);
    def_method(vm, vm.map_proto, "has", &nat_map_has);
    def_method(vm, vm.map_proto, "delete", &nat_map_delete);
    def_method(vm, vm.map_proto, "clear", &nat_map_clear);
    def_method(vm, vm.map_proto, "forEach", &nat_map_foreach);
    def_method(vm, vm.map_proto, "keys", &nat_map_keys);
    def_method(vm, vm.map_proto, "values", &nat_map_values);
    def_method(vm, vm.map_proto, "entries", &nat_map_entries);
    def_accessor(vm, vm.map_proto, "size", &nat_map_size);
    JsNative* map_it = js_new_native(&vm.heap, &nat_map_entries, "[Symbol.iterator]");
    vm.map_entries = value_cell(&map_it.head);
    js_set_prop(vm.map_proto, iter_id, value_cell(&map_it.head));

    // Set
    vm.set_proto = js_new_object(&vm.heap, vm.object_proto);
    def_tag(vm, vm.set_proto, "Set");
    JsNative* set_ctor = def_global_fn(vm, "Set", &nat_set_ctor);
    props_set_desc(&set_ctor.props, vm.atom_prototype, value_cell(&vm.set_proto.head), 0);
    def_method(vm, vm.set_proto, "add", &nat_set_add);
    def_method(vm, vm.set_proto, "has", &nat_map_has);
    def_method(vm, vm.set_proto, "delete", &nat_map_delete);
    def_method(vm, vm.set_proto, "clear", &nat_map_clear);
    def_method(vm, vm.set_proto, "forEach", &nat_map_foreach);
    def_method(vm, vm.set_proto, "keys", &nat_map_keys);
    def_method(vm, vm.set_proto, "values", &nat_map_values);
    def_method(vm, vm.set_proto, "entries", &nat_map_entries);
    def_accessor(vm, vm.set_proto, "size", &nat_map_size);
    def_method(vm, vm.set_proto, "union", &nat_set_union);
    def_method(vm, vm.set_proto, "intersection", &nat_set_intersection);
    def_method(vm, vm.set_proto, "difference", &nat_set_difference);
    def_method(vm, vm.set_proto, "symmetricDifference", &nat_set_symdifference);
    def_method(vm, vm.set_proto, "isSubsetOf", &nat_set_is_subset);
    def_method(vm, vm.set_proto, "isSupersetOf", &nat_set_is_superset);
    def_method(vm, vm.set_proto, "isDisjointFrom", &nat_set_is_disjoint);
    JsNative* set_it = js_new_native(&vm.heap, &nat_map_values, "[Symbol.iterator]");
    vm.set_values = value_cell(&set_it.head);
    js_set_prop(vm.set_proto, iter_id, value_cell(&set_it.head));
    vm.map_direct = &map_iter_direct;

    // WeakMap / WeakSet (keys held weakly; get/has/delete reuse Map's)
    vm.weakmap_proto = js_new_object(&vm.heap, vm.object_proto);
    def_tag(vm, vm.weakmap_proto, "WeakMap");
    JsNative* weakmap_ctor = def_global_fn(vm, "WeakMap", &nat_weakmap_ctor);
    props_set_desc(&weakmap_ctor.props, vm.atom_prototype, value_cell(&vm.weakmap_proto.head), 0);
    def_method(vm, vm.weakmap_proto, "set", &nat_weakmap_set);
    def_method(vm, vm.weakmap_proto, "get", &nat_map_get);
    def_method(vm, vm.weakmap_proto, "has", &nat_map_has);
    def_method(vm, vm.weakmap_proto, "delete", &nat_map_delete);
    link_ctor(vm, vm.weakmap_proto, weakmap_ctor);

    vm.weakset_proto = js_new_object(&vm.heap, vm.object_proto);
    def_tag(vm, vm.weakset_proto, "WeakSet");
    JsNative* weakset_ctor = def_global_fn(vm, "WeakSet", &nat_weakset_ctor);
    props_set_desc(&weakset_ctor.props, vm.atom_prototype, value_cell(&vm.weakset_proto.head), 0);
    def_method(vm, vm.weakset_proto, "add", &nat_weakset_add);
    def_method(vm, vm.weakset_proto, "has", &nat_map_has);
    def_method(vm, vm.weakset_proto, "delete", &nat_map_delete);
    link_ctor(vm, vm.weakset_proto, weakset_ctor);

    // Date
    vm.date_proto = js_new_object(&vm.heap, vm.object_proto);
    JsNative* date_ctor = def_global_fn(vm, "Date", &nat_date_ctor);
    props_set_desc(&date_ctor.props, vm.atom_prototype, value_cell(&vm.date_proto.head), 0);
    def_static(vm, date_ctor, "now", &nat_date_now);
    def_static(vm, date_ctor, "UTC", &nat_date_utc);
    def_static(vm, date_ctor, "parse", &nat_date_parse);
    def_method(vm, vm.date_proto, "getTime", &nat_date_gettime);
    def_method(vm, vm.date_proto, "valueOf", &nat_date_gettime);
    def_method(vm, vm.date_proto, "getFullYear", &nat_date_getfullyear);
    def_method(vm, vm.date_proto, "getMonth", &nat_date_getmonth);
    def_method(vm, vm.date_proto, "getDate", &nat_date_getdate);
    def_method(vm, vm.date_proto, "getDay", &nat_date_getday);
    def_method(vm, vm.date_proto, "getHours", &nat_date_gethours);
    def_method(vm, vm.date_proto, "getMinutes", &nat_date_getminutes);
    def_method(vm, vm.date_proto, "getSeconds", &nat_date_getseconds);
    def_method(vm, vm.date_proto, "getMilliseconds", &nat_date_getms);
    // no timezone support: the UTC accessors alias the plain ones
    def_method(vm, vm.date_proto, "getUTCFullYear", &nat_date_getfullyear);
    def_method(vm, vm.date_proto, "getUTCMonth", &nat_date_getmonth);
    def_method(vm, vm.date_proto, "getUTCDate", &nat_date_getdate);
    def_method(vm, vm.date_proto, "getUTCDay", &nat_date_getday);
    def_method(vm, vm.date_proto, "getUTCHours", &nat_date_gethours);
    def_method(vm, vm.date_proto, "getUTCMinutes", &nat_date_getminutes);
    def_method(vm, vm.date_proto, "getUTCSeconds", &nat_date_getseconds);
    def_method(vm, vm.date_proto, "getUTCMilliseconds", &nat_date_getms);
    def_method(vm, vm.date_proto, "setTime", &nat_date_settime);
    def_method(vm, vm.date_proto, "setFullYear", &nat_date_setfullyear);
    def_method(vm, vm.date_proto, "setMonth", &nat_date_setmonth);
    def_method(vm, vm.date_proto, "setDate", &nat_date_setdate);
    def_method(vm, vm.date_proto, "setHours", &nat_date_sethours);
    def_method(vm, vm.date_proto, "setMinutes", &nat_date_setminutes);
    def_method(vm, vm.date_proto, "setSeconds", &nat_date_setseconds);
    def_method(vm, vm.date_proto, "setMilliseconds", &nat_date_setms);
    def_method(vm, vm.date_proto, "setUTCFullYear", &nat_date_setfullyear);
    def_method(vm, vm.date_proto, "setUTCMonth", &nat_date_setmonth);
    def_method(vm, vm.date_proto, "setUTCDate", &nat_date_setdate);
    def_method(vm, vm.date_proto, "setUTCHours", &nat_date_sethours);
    def_method(vm, vm.date_proto, "setUTCMinutes", &nat_date_setminutes);
    def_method(vm, vm.date_proto, "setUTCSeconds", &nat_date_setseconds);
    def_method(vm, vm.date_proto, "setUTCMilliseconds", &nat_date_setms);
    def_method(vm, vm.date_proto, "getTimezoneOffset", &nat_date_tzoffset);
    def_method(vm, vm.date_proto, "toISOString", &nat_date_toiso);
    def_method(vm, vm.date_proto, "toJSON", &nat_date_tojson);
    def_method(vm, vm.date_proto, "toString", &nat_date_tostring);
    def_method(vm, vm.date_proto, "toDateString", &nat_date_todatestring);
    def_method(vm, vm.date_proto, "toTimeString", &nat_date_totimestring);
    def_method(vm, vm.date_proto, "toUTCString", &nat_date_toutcstring);
    def_method(vm, vm.date_proto, "toGMTString", &nat_date_toutcstring);
    def_method(vm, vm.date_proto, "toLocaleDateString", &nat_date_tolocaledate);
    def_method(vm, vm.date_proto, "toLocaleTimeString", &nat_date_tolocaletime);
    def_method(vm, vm.date_proto, "toLocaleString", &nat_date_tolocalestring);
    JsNative* date_tp = js_new_native(&vm.heap, &nat_date_toprimitive, "[Symbol.toPrimitive]");
    props_set_desc(&vm.date_proto.props, vm_sym_to_primitive_id(vm),
        value_cell(&date_tp.head), METHOD_ATTRS);

    // RegExp
    vm.regexp_proto = js_new_object(&vm.heap, vm.object_proto);
    JsNative* regexp_ctor = def_global_fn(vm, "RegExp", &nat_regexp_ctor);
    props_set_desc(&regexp_ctor.props, vm.atom_prototype, value_cell(&vm.regexp_proto.head), 0);
    def_method(vm, vm.regexp_proto, "test", &nat_regexp_test);
    def_method(vm, vm.regexp_proto, "exec", &nat_regexp_exec);
    def_method(vm, vm.regexp_proto, "toString", &nat_regexp_tostring);

    // timers and microtasks
    vm.timeout_proto = js_new_object(&vm.heap, vm.object_proto);
    def_method(vm, vm.timeout_proto, "unref", &nat_timeout_unref);
    def_method(vm, vm.timeout_proto, "ref", &nat_timeout_ref);
    def_method(vm, vm.timeout_proto, "hasRef", &nat_timeout_hasref);
    def_method(vm, vm.timeout_proto, "refresh", &nat_timeout_refresh);
    def_method(vm, vm.timeout_proto, "valueOf", &nat_timeout_valueof);
    ignore def_global_fn(vm, "setTimeout", &nat_set_timeout);
    ignore def_global_fn(vm, "clearTimeout", &nat_clear_timeout);
    ignore def_global_fn(vm, "setInterval", &nat_set_interval);
    ignore def_global_fn(vm, "clearInterval", &nat_clear_timeout);
    ignore def_global_fn(vm, "setImmediate", &nat_set_immediate);
    ignore def_global_fn(vm, "clearImmediate", &nat_clear_timeout);
    ignore def_global_fn(vm, "queueMicrotask", &nat_queue_microtask);
    ignore def_global_fn(vm, "atob", &nat_atob);
    ignore def_global_fn(vm, "btoa", &nat_btoa);

    // console.warn / console.info
    Value* cv = intmap_get<Value>(&vm.globals, bi_atom(vm, "console"));
    if cv != null && value_is_object(*cv) {
        JsObject* con = value_as_object(*cv);
        def_method(vm, con, "log", &nat_console_log);
        def_method(vm, con, "error", &nat_console_warn);
        def_method(vm, con, "warn", &nat_console_warn);
        def_method(vm, con, "info", &nat_console_info);
        def_method(vm, con, "dir", &nat_console_dir);
        def_method(vm, con, "assert", &nat_console_assert);
        def_method(vm, con, "count", &nat_console_count);
        def_method(vm, con, "countReset", &nat_console_count_reset);
        def_method(vm, con, "group", &nat_console_group);
        def_method(vm, con, "groupCollapsed", &nat_console_group);
        def_method(vm, con, "groupEnd", &nat_console_group_end);
        def_method(vm, con, "time", &nat_console_time);
        def_method(vm, con, "timeEnd", &nat_console_time_end);
        def_method(vm, con, "timeLog", &nat_console_time_log);
        def_method(vm, con, "trace", &nat_console_trace);
        // console.debug is console.log, as in node -- not a no-op, which is
        // what its absence amounted to
        Value logv;
        if js_get_prop(con, bi_atom(vm, "log"), &logv) {
            props_set_desc(&con.props, bi_atom(vm, "debug"), logv, METHOD_ATTRS);
        }
    }

    // proto.constructor back-links
    link_ctor(vm, vm.object_proto, object_ctor);
    link_ctor(vm, vm.array_proto, array_ctor);
    link_ctor(vm, vm.string_proto, string_ctor);
    link_ctor(vm, vm.number_proto, number_ctor);
    link_ctor(vm, vm.boolean_proto, boolean_ctor);
    link_ctor(vm, vm.error_protos[ERR_ERROR], err_ctor);
    link_ctor(vm, vm.error_protos[ERR_TYPE], te_ctor);
    link_ctor(vm, vm.error_protos[ERR_RANGE], re_ctor);
    link_ctor(vm, vm.error_protos[ERR_REF], fe_ctor);
    link_ctor(vm, vm.error_protos[ERR_SYNTAX], se_ctor);
    link_ctor(vm, vm.promise_proto, promise_ctor);
    link_ctor(vm, vm.map_proto, map_ctor);
    link_ctor(vm, vm.set_proto, set_ctor);
    link_ctor(vm, vm.date_proto, date_ctor);
    link_ctor(vm, vm.regexp_proto, regexp_ctor);

    // Buffer, text codecs, process: installed before the globalThis
    // snapshot so they are mirrored onto it.
    typedarray_install(vm);
    buffer_install(vm);
    net_install(vm);
    textcodec_install(vm);
    usp_install(vm);
    url_install(vm);
    process_install(vm);

    // globalThis. Its property operations are routed to the globals table
    // itself (OBJF_GLOBAL) rather than copying it: a snapshot would drift the
    // moment either side changed, so `globalThis.x = 1` would not define `x`
    // and a bare `x = 1` would not appear on globalThis. Only this object pays
    // for the indirection -- reading a bare name still goes straight to the
    // table. Module-local top-level declarations are unaffected, since they
    // are lexical bindings and never enter the table at all.
    vm.iter_fast = &arr_iter_fast_step;
    JsObject* gt = js_new_object(&vm.heap, vm.object_proto);
    gt.obj_flags = gt.obj_flags | OBJF_GLOBAL;
    vm.global_obj = gt;
    Value gtv = value_cell(&gt.head);
    vm_set_global(vm, "globalThis", gtv);
    // Node exposes the same global object as `global` too (=== globalThis).
    vm_set_global(vm, "global", gtv);
}
