/-
  Executable source contract for the first verified-path profile (F01).
  See docs/research/first-verified-path.md. The namespace names the intended
  workstream; admission and compilation preservation are NOT yet proved.
-/
import LeanCompilerBackend.IR

namespace LeanCompilerBackend.Verified.Source

inductive Value where
  | word (bits : BitVec 32)
  | long (bits : BitVec 64)
  deriving DecidableEq, Repr

def Value.width : Value → Width
  | .word _ => .word
  | .long _ => .long

def Value.toNat : Value → Nat
  | .word bits => bits.toNat
  | .long bits => bits.toNat

/-- Two's-complement reading at the value's own width. -/
def Value.toInt : Value → Int
  | .word bits => bits.toInt
  | .long bits => bits.toInt

def Value.constant (width : Width) (n : Int) : Value :=
  match width with
  | .word => .word (BitVec.ofInt 32 n)
  | .long => .long (BitVec.ofInt 64 n)

/-- Shift counts are same-width values reduced modulo the width, matching the
    compatibility interpreter's count mask and AArch64 LSLV/LSRV/ASRV. High
    multiplies return the upper half of the exact double-width product of the
    unsigned or signed operands. They have no QBE spelling: admission from QBE
    text never produces them, and job validation admits them only at long width. -/
inductive Binary where
  | add | sub | mul | andBits | orBits | xorBits
  | shiftLeft | logicalRight | arithmeticRight
  | mulHighUnsigned | mulHighSigned
  deriving DecidableEq, Repr

/-- Stable names for typed binary operations in diagnostics. -/
def Binary.constructorName : Binary → String
  | .add => "add" | .sub => "sub" | .mul => "mul"
  | .andBits => "andBits" | .orBits => "orBits" | .xorBits => "xorBits"
  | .shiftLeft => "shiftLeft" | .logicalRight => "logicalRight" | .arithmeticRight => "arithmeticRight"
  | .mulHighUnsigned => "mulHighUnsigned" | .mulHighSigned => "mulHighSigned"

def Binary.isHighMultiply (op : Binary) : Bool :=
  match op with
  | .mulHighUnsigned | .mulHighSigned => true
  | .add | .sub | .mul | .andBits | .orBits | .xorBits
  | .shiftLeft | .logicalRight | .arithmeticRight => false

/-- Division and remainder truncate toward zero (remainder has the dividend's
    sign). A zero divisor, and a signed minimum divided by -1, are outside the
    defined domain for all four, as in the compatibility interpreter. -/
inductive Division where
  | unsignedDiv | unsignedRem | signedDiv | signedRem
  deriving DecidableEq, Repr

inductive Comparison where
  | eq | unsignedLT | unsignedLE | signedLT | signedLE
  deriving DecidableEq, Repr

abbrev ValueId := Nat
abbrev BlockId := Nat

inductive Operand where
  | local (id : ValueId)
  | literal (value : Value)
  deriving DecidableEq, Repr

inductive Operation where
  | copy (value : Operand)
  | binary (op : Binary) (lhs rhs : Operand)
  | compare (op : Comparison) (operandWidth : Width) (lhs rhs : Operand)
  | divide (op : Division) (lhs rhs : Operand)
  deriving DecidableEq, Repr

structure Instruction where
  destination : ValueId
  width : Width
  operation : Operation
  deriving DecidableEq, Repr

structure Phi where
  destination : ValueId
  width : Width
  incoming : Array (BlockId × Operand)
  deriving DecidableEq, Repr

inductive Terminator where
  | ret (value : Operand)
  | jump (target : BlockId)
  | branch (condition : Operand) (yes no : BlockId)
  deriving DecidableEq, Repr

structure Block where
  phis : Array Phi
  instructions : Array Instruction
  terminator : Terminator
  deriving DecidableEq, Repr

/-- Raw numbered syntax, not a proof-carrying CheckedSSA. Parameters have IDs
    0..parameters.size-1; other IDs follow block/phi/instruction order. -/
structure Function where
  resultWidth : Width
  parameters : Array Width
  valueWidths : Array Width
  blocks : Array Block
  deriving DecidableEq, Repr

abbrev Environment := Array (Option Value)

structure State where
  block : BlockId
  /-- Positions below the instruction count execute the body; equality executes
      the terminator. Phis are executed atomically by the incoming edge. -/
  position : Nat
  environment : Environment
  deriving DecidableEq, Repr

inductive Fault where
  | arity | widthMismatch | missingValue (id : ValueId)
  | invalidBlock (id : BlockId) | invalidPosition
  | invalidDestination (id : ValueId) | invalidPhi (block : BlockId)
  /-- Division by zero or signed-minimum / -1: the step is stuck, so such a
      function has no behavior and no compiled-code obligation. -/
  | undefinedDivision
  deriving DecidableEq, Repr

def read (env : Environment) (width : Width) (operand : Operand)
    : Except Fault Value := do
  let value ← match operand with
    | .literal value => pure value
    | .local id => match env[id]? with
      | some (some value) => pure value
      | _ => throw (.missingValue id)
  if value.width != width then throw .widthMismatch
  pure value

def write (f : Function) (env : Environment) (id : ValueId) (value : Value)
    : Except Fault Environment := do
  let some width := f.valueWidths[id]? | throw (.invalidDestination id)
  if id >= env.size then throw (.invalidDestination id)
  if width != value.width then throw .widthMismatch
  pure (env.set! id (some value))

def binaryBits {n : Nat} (op : Binary) (a b : BitVec n) : BitVec n :=
  match op with
  | .add => a + b | .sub => a - b | .mul => a * b
  | .andBits => a &&& b | .orBits => a ||| b | .xorBits => a ^^^ b
  | .shiftLeft => a <<< (b.toNat % n)
  | .logicalRight => a >>> (b.toNat % n)
  | .arithmeticRight => a.sshiftRight (b.toNat % n)
  | .mulHighUnsigned => BitVec.ofNat n (a.toNat * b.toNat / 2 ^ n)
  | .mulHighSigned => BitVec.ofInt n (a.toInt * b.toInt / 2 ^ n)

def evaluateBinary (op : Binary) : Value → Value → Except Fault Value
  | .word a, .word b => .ok (.word (binaryBits op a b))
  | .long a, .long b => .ok (.long (binaryBits op a b))
  | _, _ => .error .widthMismatch

def divisionBits {n : Nat} (op : Division) (a b : BitVec n) : BitVec n :=
  match op with
  | .unsignedDiv => a / b | .unsignedRem => a % b
  | .signedDiv => a.sdiv b | .signedRem => a.srem b

def divisionDefined {n : Nat} (op : Division) (a b : BitVec n) : Bool :=
  b != 0 && match op with
    | .unsignedDiv | .unsignedRem => true
    | .signedDiv | .signedRem => !(a == BitVec.intMin n && b == BitVec.allOnes n)

def evaluateDivision (op : Division) : Value → Value → Except Fault Value
  | .word a, .word b =>
    if divisionDefined op a b then .ok (.word (divisionBits op a b)) else .error .undefinedDivision
  | .long a, .long b =>
    if divisionDefined op a b then .ok (.long (divisionBits op a b)) else .error .undefinedDivision
  | _, _ => .error .widthMismatch

def evaluateComparison (op : Comparison) (a b : Value) : Except Fault Value := do
  if a.width != b.width then throw .widthMismatch
  let result := match op with
    | .eq => a.toNat == b.toNat
    | .unsignedLT => a.toNat < b.toNat
    | .unsignedLE => a.toNat ≤ b.toNat
    | .signedLT => a.toInt < b.toInt
    | .signedLE => a.toInt ≤ b.toInt
  pure (.word (if result then 1 else 0))

def evaluate (env : Environment) (i : Instruction) : Except Fault Value := do
  match i.operation with
  | .copy operand => read env i.width operand
  | .binary op lhs rhs =>
    evaluateBinary op (← read env i.width lhs) (← read env i.width rhs)
  | .compare op width lhs rhs =>
    if i.width != .word then throw .widthMismatch
    evaluateComparison op (← read env width lhs) (← read env width rhs)
  | .divide op lhs rhs =>
    evaluateDivision op (← read env i.width lhs) (← read env i.width rhs)

/-- Every operand is read from the old environment before any phi destination
    changes. Missing and duplicate predecessor entries fail explicitly. -/
def transfer (f : Function) (predecessor target : BlockId) (env : Environment)
    : Except Fault State := do
  let some block := f.blocks[target]? | throw (.invalidBlock target)
  let mut pending : Array (ValueId × Value) := #[]
  for phi in block.phis do
    let incoming := phi.incoming.filter (·.1 == predecessor)
    if incoming.size != 1 || pending.any (·.1 == phi.destination) then
      throw (.invalidPhi target)
    let some (_, operand) := incoming[0]? | throw (.invalidPhi target)
    pending := pending.push (phi.destination, ← read env phi.width operand)
  let mut updated := env
  for (id, value) in pending do
    updated ← write f updated id value
  pure { block := target, position := 0, environment := updated }

inductive Transition where
  | next (state : State)
  | returned (value : Value)
  deriving DecidableEq, Repr

def initial (f : Function) (arguments : Array Value) : Except Fault State := do
  if arguments.size != f.parameters.size then throw .arity
  let some entry := f.blocks[0]? | throw (.invalidBlock 0)
  if !entry.phis.isEmpty then throw (.invalidPhi 0)
  let mut env : Environment := Array.replicate f.valueWidths.size none
  for i in [:arguments.size] do
    let some argument := arguments[i]? | throw .arity
    let some width := f.parameters[i]? | throw .arity
    if argument.width != width then throw .widthMismatch
    env ← write f env i argument
  pure { block := 0, position := 0, environment := env }

def step (f : Function) (state : State) : Except Fault Transition := do
  let some block := f.blocks[state.block]? | throw (.invalidBlock state.block)
  if state.position < block.instructions.size then
    let some inst := block.instructions[state.position]? | throw .invalidPosition
    let value ← evaluate state.environment inst
    let env ← write f state.environment inst.destination value
    pure (.next { state with position := state.position + 1, environment := env })
  else if state.position == block.instructions.size then
    match block.terminator with
    | .ret operand => pure (.returned (← read state.environment f.resultWidth operand))
    | .jump target => .next <$> transfer f state.block target state.environment
    | .branch operand yes no =>
      let condition ← read state.environment .word operand
      .next <$> transfer f state.block (if condition.toNat != 0 then yes else no) state.environment
  else throw .invalidPosition

/-- Small steps do not contain an interpreter fuel counter. -/
def Step (f : Function) (s t : State) : Prop := step f s = .ok (.next t)

inductive Steps (f : Function) : Nat → State → State → Prop where
  | zero (s) : Steps f 0 s s
  | succ : Step f s t → Steps f n t u → Steps f (n + 1) s u

def Returns (f : Function) (s : State) (value : Value) : Prop :=
  ∃ n t, Steps f n s t ∧ step f t = .ok (.returned value)

/-- Arbitrarily long finite nonreturning prefixes in a deterministic transition
    system. This predicate is not inferred from any finite test budget. -/
def Diverges (f : Function) (s : State) : Prop :=
  ∀ n, ∃ t, Steps f n s t

inductive Behavior where
  | returned (value : Value)
  | diverges
  deriving DecidableEq, Repr

def HasBehavior (f : Function) (arguments : Array Value) (behavior : Behavior) : Prop :=
  ∃ s, initial f arguments = .ok s ∧ match behavior with
    | .returned value => Returns f s value
    | .diverges => Diverges f s

inductive RunResult where
  | returned (value : Value)
  | exhausted (state : State)
  | stuck (fault : Fault)
  deriving DecidableEq, Repr

/-- Fuel counts individual body/terminator steps, unlike the compatibility
    interpreter's block budget. Exhaustion is inconclusive, not divergence. -/
def run (f : Function) : Nat → State → RunResult
  | 0, state => .exhausted state
  | fuel + 1, state => match step f state with
    | .error fault => .stuck fault
    | .ok (.returned value) => .returned value
    | .ok (.next next) => run f fuel next

def evaluateFunction (f : Function) (arguments : Array Value) (fuel : Nat) : RunResult :=
  match initial f arguments with
  | .error fault => .stuck fault
  | .ok state => run f fuel state

/-- A successful bounded evaluation witnesses a return in the unbounded
    small-step semantics. This does not prove admission or compilation sound. -/
theorem run_return_sound (f : Function) (fuel : Nat) (s : State) (v : Value)
    (h : run f fuel s = .returned v) : Returns f s v := by
  induction fuel generalizing s with
  | zero => simp [run] at h
  | succ fuel ih =>
    cases hs : step f s with
    | error fault => simp [run, hs] at h
    | ok transition =>
      cases transition with
      | returned value =>
        have hv : value = v := by simpa [run, hs] using h
        subst value
        exact ⟨0, s, .zero s, hs⟩
      | next t =>
        have ht : run f fuel t = .returned v := by simpa [run, hs] using h
        obtain ⟨n, u, steps, result⟩ := ih t ht
        exact ⟨n + 1, u, .succ hs steps, result⟩

theorem step_deterministic (f : Function) (s t u : State)
    (ht : Step f s t) (hu : Step f s u) : t = u := by
  unfold Step at ht hu
  have h := ht.symm.trans hu
  cases h
  rfl

end LeanCompilerBackend.Verified.Source

-- Equation-lemma owners. Lean realizes a definition's equation lemmas (`f.eq_<n>`, `f.eq_def`,
-- `else_eq`, `congr_simp`, ...) lazily, in the first module that needs them, with match support
-- private to that module, so two independent importers would export one theorem name with
-- different proof bodies (Concrete ISS-0085). This module realizes once every such lemma of its
-- definitions that an importer uses (proof modules here, and dependents such as Concrete), so
-- every importer shares this realization. `eq_1` realizes every `eq_<n>`.
#guard_msgs (drop info) in #print axioms LeanCompilerBackend.Verified.Source.Block.instructions.eq_1
#guard_msgs (drop info) in #print axioms LeanCompilerBackend.Verified.Source.Block.phis.eq_1
#guard_msgs (drop info) in #print axioms LeanCompilerBackend.Verified.Source.Block.terminator.eq_1
#guard_msgs (drop info) in #print axioms LeanCompilerBackend.Verified.Source.Function.blocks.eq_1
#guard_msgs (drop info) in #print axioms LeanCompilerBackend.Verified.Source.Function.parameters.eq_1
#guard_msgs (drop info) in #print axioms LeanCompilerBackend.Verified.Source.Function.resultWidth.eq_1
#guard_msgs (drop info) in #print axioms LeanCompilerBackend.Verified.Source.Function.valueWidths.eq_1
#guard_msgs (drop info) in #print axioms LeanCompilerBackend.Verified.Source.Step.eq_1
#guard_msgs (drop info) in #print axioms LeanCompilerBackend.Verified.Source.Value.constant.eq_1
#guard_msgs (drop info) in #print axioms LeanCompilerBackend.Verified.Source.Value.toInt.eq_1
#guard_msgs (drop info) in #print axioms LeanCompilerBackend.Verified.Source.Value.toNat.eq_1
#guard_msgs (drop info) in #print axioms LeanCompilerBackend.Verified.Source.Value.width.eq_1
#guard_msgs (drop info) in #print axioms LeanCompilerBackend.Verified.Source.binaryBits.eq_1
#guard_msgs (drop info) in #print axioms LeanCompilerBackend.Verified.Source.divisionBits.eq_1
#guard_msgs (drop info) in #print axioms LeanCompilerBackend.Verified.Source.evaluate.eq_1
#guard_msgs (drop info) in #print axioms LeanCompilerBackend.Verified.Source.evaluateBinary._sparseCasesOn_1.else_eq
#guard_msgs (drop info) in #print axioms LeanCompilerBackend.Verified.Source.evaluateBinary._sparseCasesOn_2.else_eq
#guard_msgs (drop info) in #print axioms LeanCompilerBackend.Verified.Source.evaluateBinary.eq_1
#guard_msgs (drop info) in #print axioms LeanCompilerBackend.Verified.Source.evaluateComparison.eq_1
#guard_msgs (drop info) in #print axioms LeanCompilerBackend.Verified.Source.evaluateDivision.eq_1
#guard_msgs (drop info) in #print axioms LeanCompilerBackend.Verified.Source.initial.eq_1
#guard_msgs (drop info) in #print axioms LeanCompilerBackend.Verified.Source.instDecidableEqFunction.decEq.eq_1
#guard_msgs (drop info) in #print axioms LeanCompilerBackend.Verified.Source.instDecidableEqFunction.eq_1
#guard_msgs (drop info) in #print axioms LeanCompilerBackend.Verified.Source.read._sparseCasesOn_1.else_eq
#guard_msgs (drop info) in #print axioms LeanCompilerBackend.Verified.Source.read.eq_1
#guard_msgs (drop info) in #print axioms LeanCompilerBackend.Verified.Source.step.eq_1
#guard_msgs (drop info) in #print axioms LeanCompilerBackend.Verified.Source.transfer.eq_1
#guard_msgs (drop info) in #print axioms LeanCompilerBackend.Verified.Source.write.eq_1
