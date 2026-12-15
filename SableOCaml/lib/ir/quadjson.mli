(** Quad IR as JSON, in the format of Sable/lean/QUAD.md (Sable/sable/quadjson.py).
    Operands are a temp (a JSON integer) or [{"imm": v}]. *)

(** The module as [json.dumps] prints it. *)
val to_string : Quad.module_ -> string

(** Raises [Json.Error] for a malformed file or one that is not a Quad module. *)
val of_string : string -> Quad.module_
