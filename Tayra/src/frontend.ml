let read_file path = In_channel.with_open_bin path In_channel.input_all
let load_string ?top ~file src = Check.check ?top (Parser.parse ~file src)
let load ?top path = load_string ?top ~file:path (read_file path)
