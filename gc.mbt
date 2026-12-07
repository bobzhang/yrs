///|
pub fn Doc::skip_gc(self : Doc) -> Bool {
  !self.wire_gc
}

///|
fn Doc::gc_children(self : Doc, branch : Branch) -> Array[Item] {
  let children = []
  let seen : Set[Id] = Set([])
  let mut cursor = branch.head
  while cursor is Some(id) && !seen.contains(id) {
    seen.insert(id)
    let child = self.items[id]
    children.push(child)
    cursor = child.right
  }
  for id in branch.values.values() {
    let mut cursor = Some(id)
    while cursor is Some(id) && !seen.contains(id) {
      seen.insert(id)
      let child = self.items[id]
      children.push(child)
      cursor = child.left
    }
  }
  children
}

///|
fn Doc::has_undo_retention(self : Doc, item : Item) -> Bool {
  guard item.parent is Some(parent) else { return false }
  self.undo_retention
  .values()
  .any(retention => {
    retention.overlaps(item) && self.in_undo_scope(retention.scope, parent)
  })
}

///|
// A retained descendant also protects the identity and payload of its owners.
// Visit only branches the collector would traverse, caching each decision for
// the duration of this collection.
fn Doc::kept_for_undo(self : Doc, item : Item, kept : Map[Id, Bool]) -> Bool {
  if kept.get(item.id) is Some(keep) {
    return keep
  }
  if self.has_undo_retention(item) {
    return true
  }
  guard item.content is Shared(_) &&
    self.roots.get(Nested(item.id)) is Some(branch) else {
    return false
  }
  // A restored map item may link to a value under an older owner.
  let parent : Parent? = Some(Nested(item.id))
  let children = self
    .gc_children(branch)
    .filter(child => child.parent == parent)
  let work : Array[(Item, Array[Item]?)] = [(item, Some(children))]
  for child in children {
    work.push((child, None))
  }
  while work.pop() is Some((current, children)) {
    if kept.contains(current.id) {
      continue
    }
    if children is Some(children) {
      kept[current.id] = children.any(child => kept[child.id])
    } else if self.has_undo_retention(current) {
      kept[current.id] = true
    } else if current.content is Shared(_) &&
      self.roots.get(Nested(current.id)) is Some(branch) {
      let parent : Parent? = Some(Nested(current.id))
      let children = self
        .gc_children(branch)
        .filter(child => child.parent == parent)
      work.push((current, Some(children)))
      for child in children {
        work.push((child, None))
      }
    } else {
      kept[current.id] = false
    }
  }
  kept[item.id]
}

///|
fn Doc::collect_garbage(
  self : Doc,
  ranges : Array[(UInt64, UInt32, UInt32)],
) -> Unit {
  if ranges.is_empty() {
    return
  }
  let has_retention = self.undo_retention
    .values()
    .any(retention => !retention.clients.is_empty())
  let kept : Map[Id, Bool] = Map([])
  let pending : Array[(Item, Bool)] = []
  for (client, start, end) in ranges {
    let blocks = self.clients.get(client).unwrap_or([])
    for i in first_block_after(blocks, start)..<blocks.length() {
      let item = blocks[i]
      if item.id.clock >= end {
        break
      }
      if item.id.clock + item.content.length().reinterpret_as_uint() > start {
        pending.push((item, false))
      }
    }
  }
  while pending.pop() is Some((item, parent_gc)) {
    if !item.deleted ||
      item.content is Garbage(_) ||
      (has_retention && self.kept_for_undo(item, kept)) {
      continue
    }
    if item.content is Shared(_) &&
      self.roots.get(Nested(item.id)) is Some(branch) {
      for child in self.gc_children(branch) {
        pending.push((child, true))
      }
      branch.position_hint = None
      branch.head = None
      branch.content_length = 0
      branch.values.clear()
      branch.heads.clear()
    }
    let length = item.content.length()
    item.content = if parent_gc { Garbage(length) } else { Deleted(length) }
    if self.active_transaction is Some(txn) {
      txn.track_merge(item)
    }
  }
}

///|
/// Collect deleted content not retained for undo, even when skip_gc is true.
/// Historical snapshots cannot reconstruct content once it has been collected.
pub fn Transaction::gc(self : Transaction, delete_set? : IdSet) -> Unit {
  guard !self.closed else { abort("transaction is already closed") }
  guard !self.document.notifying_transaction else {
    abort("cannot collect inside a read-only observer")
  }
  if delete_set is Some(set) {
    let selected = []
    for (client, start, end) in set.ranges() {
      if self.document.find({ client, clock: start, }) is Some(first) {
        let mut cursor = start.to_uint64()
        for block in self.document.clients.get(client).unwrap_or([]) {
          if block.id.clock < first.id.clock {
            continue
          }
          cursor += block.content.length().to_uint64()
          if cursor > end.to_uint64() {
            break
          }
          selected.push(
            (
              client,
              block.id.clock,
              block.id.clock + block.content.length().reinterpret_as_uint(),
            ),
          )
        }
      }
    }
    self.document.collect_garbage(selected)
    return
  }
  let ranges = []
  for client, blocks in self.document.clients {
    for item in blocks {
      if item.deleted {
        ranges.push(
          (
            client,
            item.id.clock,
            item.id.clock + item.content.length().reinterpret_as_uint(),
          ),
        )
      }
    }
  }
  self.document.collect_garbage(ranges)
}

///|
pub fn Doc::gc(self : Doc, delete_set? : IdSet) -> Unit {
  self.with_mutation(fn() { self.active_transaction.unwrap().gc(delete_set?) })
}
