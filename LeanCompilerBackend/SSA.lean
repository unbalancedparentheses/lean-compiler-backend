/- QBE-compatible mutable-temporary to SSA construction.
   Read a varName at a block boundary through predecessor definitions, inserting
   phis on demand. Cache join placeholders before recursion to close loop edges.
   This is an executable compatibility pass, not a proved transformation. -/
import LeanCompilerBackend.Validate

namespace LeanCompilerBackend.SSA

/-- Choose the shortest underscore extension which prefixes no existing name.
    A single sparse name may contain arbitrarily many underscores, so counting
    names does not bound the required suffix length. Scan each matching name once. -/
def freshNamePrefix (base : String) (names : Array String) : String := Id.run do
  let mut count := 0
  for name in names do
    if name.startsWith base then
      let depth := ((name.toList.drop base.length).takeWhile (· == '_')).length
      count := max count (depth + 1)
  return base ++ String.ofList (List.replicate count '_')


private abbrev Bindings := Std.HashMap String String

private structure Plan where
  block : Block
  phiNames : Array String
  instructionNames : Array (Option String)
  outgoing : Bindings
  deriving Inhabited

private structure State where
  plans : Array Plan := #[]
  types : Std.HashMap String (Width × Bool) := {}
  indices : Std.HashMap String Nat := {}
  predecessors : Array (Array Nat) := #[]
  parameters : Bindings := {}
  cache : Std.HashMap (String × String) String := {}
  visiting : Std.HashSet (String × String) := {}
  generated : List (String × Phi) := []
  namePrefix : String := "lcb.ssa."
  next : Nat := 0

private abbrev M := StateT State (Except String)

private def fresh : M String := do
  let s ← get
  set { s with next := s.next + 1 }
  pure (s.namePrefix ++ toString s.next)

private def bind (bindings : Bindings) (name value : String) : Bindings :=
  bindings.insert name value

private def readAt : Nat → String → String → Bool → M String
  | 0, _, _, _ => throw "SSA construction recursion resource limit exceeded"
  | fuel + 1, label, varName, atEnd => do
    let s ← get
    let some index := s.indices[label]? | throw s!"SSA construction: unknown block @{label}"
    let plan := s.plans[index]!
    if atEnd then
      if let some name := plan.outgoing[varName]? then return name
      return ← readAt fuel label varName false
    if let some name := s.cache[(label, varName)]? then return name
    if label == s.plans[0]!.block.label then
      let some name := s.parameters[varName]?
        | throw s!"SSA construction: undefined temporary %{varName} at entry"
      return name
    let preds := s.predecessors[index]!
    if preds.isEmpty then throw s!"SSA construction: undefined temporary %{varName} in unreachable @{label}"
    if preds.size == 1 then
      if s.visiting.contains (label, varName) then
        throw s!"SSA construction: undefined temporary %{varName} in predecessor cycle"
      modify fun s => { s with visiting := s.visiting.insert (label, varName) }
      let name ← readAt fuel s.plans[preds[0]!]!.block.label varName true
      modify fun s => { s with cache := s.cache.insert (label, varName) name, visiting := s.visiting.erase (label, varName) }
      return name
    let some (width, floating) := s.types[varName]?
      | throw s!"SSA construction: undefined temporary %{varName}"
    let name ← fresh
    -- A join placeholder closes cycles through this block. Earlier single-edge
    -- visits may now resolve through it, so only cycles since this progress are
    -- undefined. Keeping those earlier visits would reject valid loop live-ins.
    modify fun s => { s with cache := s.cache.insert (label, varName) name, visiting := {} }
    let incoming ← preds.mapM fun pred => do
      let label := s.plans[pred]!.block.label
      pure (label, Operand.temporary (← readAt fuel label varName true))
    let phi : Phi := { destination := name, width, floating, incoming }
    modify fun s => { s with generated := (label, phi) :: s.generated }
    return name

private def operand (label : String) (locals : Bindings) : Operand → M Operand
  | .temporary name => do
    let renamed ← match locals[name]? with
      | some value => pure value
      | none => readAt 32768 label name false
    pure (.temporary renamed)
  | value => pure value

private def target (map : Operand → M Operand) : CallTarget → M CallTarget
  | .direct name => pure (.direct name)
  | .indirect value => return .indirect (← map value)

private def arguments (map : Operand → M Operand) (args : Array CallArgument) : M (Array CallArgument) :=
  args.mapM fun arg => do pure { arg with value := ← map arg.value }

private def operation (map : Operand → M Operand) : Operation → M Operation
  | .copy x => return .copy (← map x)
  | .cast x => return .cast (← map x)
  | .convert op x => return .convert op (← map x)
  | .unary op x => return .unary op (← map x)
  | .floatNegate x => return .floatNegate (← map x)
  | .binary op x y => return .binary op (← map x) (← map y)
  | .floatBinary op x y => return .floatBinary op (← map x) (← map y)
  | .divide op x y => return .divide op (← map x) (← map y)
  | .compare op width x y => return .compare op width (← map x) (← map y)
  | .floatCompare op width x y => return .floatCompare op width (← map x) (← map y)
  | .allocate alignment x => return .allocate alignment (← map x)
  | .load kind x => return .load kind (← map x)
  | .vaArg x => return .vaArg (← map x)
  | .call callee args variadic => return .call (← target map callee) (← arguments map args) variadic

private def rewriteBlock (plan : Plan) : M Block := do
  let initial ← get
  let mut locals := if plan.block.label == initial.plans[0]!.block.label then initial.parameters else {}
  let mut phis := #[]
  for i in [:plan.block.phis.size] do
    let phi := plan.block.phis[i]!
    let incoming ← phi.incoming.mapM fun (label, value) => do
      let value ← match value with
        | .temporary name => pure (.temporary (← readAt 32768 label name true))
        | _ => pure value
      pure (label, value)
    phis := phis.push { phi with destination := plan.phiNames[i]!, incoming }
    locals := bind locals phi.destination plan.phiNames[i]!
  let mut instructions := #[]
  for i in [:plan.block.instructions.size] do
    let map := operand plan.block.label locals
    let statement : Statement ← match plan.block.instructions[i]! with
      | .assign inst => do
        let some name := plan.instructionNames[i]! | throw "SSA construction: missing definition plan"
        let op ← operation map inst.operation
        locals := bind locals inst.destination name
        pure (.assign { inst with destination := name, operation := op })
      | .store width x address => pure (.store width (← map x) (← map address))
      | .storeFloat width x address => pure (.storeFloat width (← map x) (← map address))
      | .callVoid callee args variadic => pure (.callVoid (← target map callee) (← arguments map args) variadic)
      | .vaStart x => pure (.vaStart (← map x))
      | .blit x y size => pure (.blit (← map x) (← map y) size)
    instructions := instructions.push statement
  let map := operand plan.block.label locals
  let terminator : Terminator ← match plan.block.terminator with
    | .ret value => pure (.ret (← value.mapM map))
    | .branch value yes no => pure (.branch (← map value) yes no)
    | .jump label => pure (.jump label)
    | .halt => pure .halt
  pure { plan.block with phis, instructions, terminator }

private def addType (types : Std.HashMap String (Width × Bool)) (name : String) (width : Width)
    (floating : Bool) : Except String (Std.HashMap String (Width × Bool)) := do
  if !validIdentifier name then throw "SSA construction: invalid temporary name"
  if let some (oldWidth, oldFloating) := types[name]? then
    if oldFloating != floating || (floating && oldWidth != width) then
      throw s!"SSA construction: inconsistent types for mutable temporary %{name}"
    let merged := if oldWidth == .word || width == .word then Width.word else .long
    return types.insert name (merged, floating)
  pure (types.insert name (width, floating))

/-- QBE merges mutable integer w/l definitions to a word class before SSA.
    Check only these newly admitted names against raw operand roles, including
    dead blocks. Renaming must not hide an invalid long use of the merged name.
    Other operand validation remains in the ordinary validator. -/
private def checkMixedUses (f : Function) (types : Std.HashMap String (Width × Bool))
    : Except String Unit := do
  let mixed := f.locals.foldl (fun names (name, width) =>
    if width == .long && types[name]? == some (.word, false) then names.insert name else names)
      ({} : Std.HashSet String)
  if mixed.isEmpty then return
  let check := fun (width : Width) (floating : Bool) (value : Operand) => do
    if let .temporary name := value then
      if mixed.contains name && (width != .word || floating) then
        throw s!"SSA construction: mixed w/l temporary %{name} requires a word use"
  let call := fun (target : CallTarget) (args : Array CallArgument) => do
    if let .indirect value := target then check .long false value
    for arg in args do check arg.width arg.floating arg.value
  for block in f.blocks do
    for phi in block.phis do
      -- QBE checks explicit phi inputs against the destination's merged class.
      let (width, floating) := (types[phi.destination]?).getD (phi.width, phi.floating)
      for (_, value) in phi.incoming do check width floating value
    for statement in block.instructions do
      match statement with
      | .store width value address =>
        check width.valueWidth false value
        check .long false address
      | .storeFloat width value address =>
        check width true value
        check .long false address
      | .callVoid target args _ => call target args
      | .vaStart address => check .long false address
      | .blit source destination _ =>
        check .long false source
        check .long false destination
      | .assign inst =>
        match inst.operation with
        | .copy value => check inst.width inst.floating value
        | .cast value => check inst.width (!inst.floating) value
        | .convert op value => check op.inputWidth op.inputFloating value
        | .unary op value => check (op.inputWidth inst.width) false value
        | .binary op a b =>
          check inst.width false a
          check (op.rhsWidth inst.width) false b
        | .divide _ a b =>
          check inst.width false a
          check inst.width false b
        | .compare _ width a b =>
          check width false a
          check width false b
        | .floatBinary _ a b =>
          check inst.width true a
          check inst.width true b
        | .floatNegate value => check inst.width true value
        | .floatCompare _ width a b =>
          check width true a
          check width true b
        | .load _ address | .vaArg address | .allocate _ address => check .long false address
        | .call target args _ => call target args
    match block.terminator with
    | .ret (some value) => check (f.resultWidth.getD .word) f.resultFloating value
    | .branch value _ _ => check .word false value
    | _ => pure ()

/-- `construct`, given `CFG.build f` when the caller has it (only labels, terminators
    and block order determine it). `validateUnchanged` also checks the already-SSA
    fast path, for callers that need every successful result to be validated. -/
def constructWithGraph (f : Function) (known : Option CFG.Graph := none)
    (validateUnchanged : Bool := false) : Except String Function := do
  let names := f.locals.toList.map (·.1)
  let mut seen : Std.HashSet String := {}
  let mut duplicate := false
  for name in names do
    if seen.contains name then duplicate := true
    seen := seen.insert name
  if !duplicate then
    if validateUnchanged then validateFunction f true
    return f
  if f.blocks.isEmpty then throw "SSA construction: function has no entry block"
  let parameters := f.parameters.toList.map (·.name)
  if parameters.eraseDups.length != parameters.length then throw "duplicate parameter"
  let labels := f.blocks.toList.map (·.label)
  if labels.eraseDups.length != labels.length then throw "duplicate block label"
  let mut types : Std.HashMap String (Width × Bool) := {}
  for p in f.parameters do types ← addType types p.name p.width p.floating
  for block in f.blocks do
    if !validIdentifier block.label then throw "SSA construction: invalid block name"
    for label in block.terminator.successors do
      if !labels.contains label then throw s!"unknown block @{label}"
      if label == f.blocks[0]!.label then throw "QBE entry block must not be a jump target"
    let phiNames := block.phis.toList.map (·.destination)
    if phiNames.eraseDups.length != phiNames.length then throw "duplicate phi destination"
    for phi in block.phis do types ← addType types phi.destination phi.width phi.floating
    for statement in block.instructions do
      if let .assign inst := statement then types ← addType types inst.destination inst.width inst.floating
  checkMixedUses f types
  let namePrefix := freshNamePrefix "lcb.ssa." names.toArray
  let build : M Function := do
    let parameters ← f.parameters.mapM fun p => do
      let name ← fresh
      modify fun s => { s with parameters := bind s.parameters p.name name }
      pure { p with name }
    let mut plans := #[]
    for block in f.blocks do
      let initial ← get
      let mut outgoing := if block.label == f.blocks[0]!.label then initial.parameters else {}
      let mut phiNames := #[]
      for phi in block.phis do
        let name ← fresh
        phiNames := phiNames.push name
        outgoing := bind outgoing phi.destination name
      let mut instructionNames := #[]
      for statement in block.instructions do
        if let .assign inst := statement then
          let name ← fresh
          instructionNames := instructionNames.push (some name)
          outgoing := bind outgoing inst.destination name
        else instructionNames := instructionNames.push none
      plans := plans.push { block, phiNames, instructionNames, outgoing }
    modify fun s => { s with plans }
    let blocks ← plans.mapM rewriteBlock
    -- Group the generated phis by block once (oldest first, as they were made),
    -- instead of filtering the whole list again for every block.
    let s ← get
    let generated := s.generated.reverse.foldl (init := Array.replicate blocks.size #[])
      -- (`modify` ignores the out-of-range default, as filtering found no block)
      fun groups (label, phi) => groups.modify (s.indices.getD label blocks.size) (·.push phi)
    let blocks := blocks.mapIdx fun i block => { block with
      phis := block.phis ++ generated[i]! }
    pure { f with parameters, blocks }
  let graph ← match known with
    | some graph => pure graph
    | none => CFG.build f
  let (result, _) ← build.run { types, namePrefix, indices := graph.indices, predecessors := graph.predecessors }
  match validateFunction result true with
  | .ok () => pure result
  | .error error => throw s!"constructed SSA failed validation: {error}"

/-- Leave already-SSA inputs unchanged; mutable input is renamed and validated.
    The original first-path importer does not invoke this pass. -/
def construct (f : Function) : Except String Function :=
  constructWithGraph f

/-- QBE fixtures may assign an unused scalar result from a defined void callee.
    Drop that dead result after SSA renaming; never manufacture a value that can
    be observed, and retain result-signature checks for every used temporary. -/
private def discardUnusedVoidResults (voidNames : Std.HashSet String) (f : Function) : Function := Id.run do
  let mut used : List String := []
  for block in f.blocks do
    let terms := match block.terminator with
      | .ret (some value) | .branch value _ _ => [value]
      | _ => []
    let operands := block.phis.toList.flatMap (fun phi => phi.incoming.toList.map (·.2)) ++
      block.instructions.toList.flatMap Statement.operands ++ terms
    for operand in operands do
      if let .temporary name := operand then used := name :: used
  let blocks := f.blocks.map fun block =>
    { block with instructions := block.instructions.map fun statement =>
      match statement with
      | .assign inst => match inst.operation with
        | .call (.direct name) arguments variadic =>
          if inst.callAggregate.isNone && !used.contains inst.destination &&
              voidNames.contains name then
            .callVoid (.direct name) arguments variadic
          else statement
        | _ => statement
      | _ => statement }
  return { f with blocks }

/-- QBE checks the local-name/type inventory before dead-block pruning.
    Preserve rejection of undefined temporaries and conflicting mutable types,
    including in regions with no path from entry. -/
private def checkRawLocals (f : Function) : Except String Unit := do
  let mut types : Std.HashMap String (Width × Bool) := {}
  for p in f.parameters do types ← addType types p.name p.width p.floating
  for b in f.blocks do
    for p in b.phis do types ← addType types p.destination p.width p.floating
    for s in b.instructions do
      if let .assign i := s then types ← addType types i.destination i.width i.floating
  checkMixedUses f types
  let defined := fun v => match v with
    | .temporary name => if types.contains name then pure () else throw s!"undefined temporary %{name}"
    | _ => pure ()
  for b in f.blocks do
    for p in b.phis do
      for (_, v) in p.incoming do defined v
    for s in b.instructions do
      for v in s.operands do defined v
    match b.terminator with
    | .ret (some v) | .branch v .. => defined v
    | _ => pure ()

/-- Normalize only the explicitly uncertified compatibility module. -/
def constructModule (m : LeanCompilerBackend.Module) : Except String LeanCompilerBackend.Module := do
  let functions ← m.functions.mapM fun f => do
    -- QBE fillcfg prunes unreachable predecessors before SSA/dominance.
    -- Keep the raw resource boundary rather than allowing dead input to evade it.
    if f.blocks.size > maxCompatibilityBlocks then throw "function exceeds 4096-block limit"
    let count := f.blocks.foldl (fun n b => n + b.instructions.size + b.phis.size) 0
    if count > maxCompatibilityInstructions then throw s!"function exceeds {maxCompatibilityInstructions}-instruction/phi limit"
    checkRawLocals f
    let f ← CFG.pruneUnreachable f
    match construct f with
    | .ok result => pure result
    | .error error => throw s!"function ${f.name}: {error}"
  let voidNames := functions.foldl (fun names f => if f.resultWidth.isNone then names.insert f.name else names) ({} : Std.HashSet String)
  let functions := functions.map (discardUnusedVoidResults voidNames)
  let result := { m with functions }
  validateModule result
  pure result

end LeanCompilerBackend.SSA

-- Equation-lemma owners. Lean realizes a definition's equation lemmas (`f.eq_<n>`, `f.eq_def`,
-- `else_eq`, `congr_simp`, ...) lazily, in the first module that needs them, with match support
-- private to that module, so two independent importers would export one theorem name with
-- different proof bodies (Concrete ISS-0085). This module realizes once every such lemma of its
-- definitions that an importer uses (proof modules here, and dependents such as Concrete), so
-- every importer shares this realization. `eq_1` realizes every `eq_<n>`.
#guard_msgs (drop info) in #print axioms LeanCompilerBackend.SSA.freshNamePrefix.eq_1
