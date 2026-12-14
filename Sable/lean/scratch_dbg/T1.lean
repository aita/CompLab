def body {σ} (r : ST.Ref σ Nat) (k : Nat) : ST σ Unit := do
  let mut x := k
  if let some y := (if k % 3 == 0 then some k else none) then
    x := x + y
  for j in [0:2] do
    r.modify (· + x + j)

def f (n : Nat) : Nat := runST fun σ => do
  let r : ST.Ref σ Nat ← ST.mkRef 0
  for k in [0:n] do
    body r k
  r.get

def step {σ} (r : ST.Ref σ Nat) (c : ST.Ref σ Nat) (n : Nat) : ST σ Bool := do
  let k ← c.get
  if k ≥ n then return false
  if k % 2 == 0 then body r k else r.modify (· + 1)
  c.set (k + 1)
  return true

def g (n : Nat) : Nat := runST fun σ => do
  let r : ST.Ref σ Nat ← ST.mkRef 0
  let c : ST.Ref σ Nat ← ST.mkRef 0
  repeat
    if !(← step r c n) then break
  r.get

def main (args : List String) : IO Unit := do
  let n := args[0]!.toNat!
  if args[1]! == "f" then IO.println (f n) else IO.println (g n)
