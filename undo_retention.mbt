///|
// A sparse tree of aligned clock ranges. A positive count covers the entire
// node; children keep independent counts for overlapping stack entries.
priv struct UndoClockRange {
  mut count : Int32
  mut left : UndoClockRange?
  mut right : UndoClockRange?
}

///|
priv struct UndoRetention {
  scope : Set[Parent]
  clients : Map[UInt64, UndoClockRange]
}

///|
let undo_clock_limit : UInt64 = 0x1_0000_0000UL

///|
fn adjust_undo_range(
  previous : UndoClockRange?,
  low : UInt64,
  high : UInt64,
  start : UInt64,
  end : UInt64,
  change : Int32,
) -> UndoClockRange? {
  let node = previous.unwrap_or_else(() => {
    count: 0,
    left: None,
    right: None,
  })
  if start <= low && high <= end {
    node.count += change
  } else {
    let middle = (low + high) / 2UL
    if start < middle {
      node.left = adjust_undo_range(node.left, low, middle, start, end, change)
    }
    if end > middle {
      node.right = adjust_undo_range(
        node.right,
        middle,
        high,
        start,
        end,
        change,
      )
    }
  }
  if node.count == 0 && node.left is None && node.right is None {
    None
  } else {
    Some(node)
  }
}

///|
fn undo_range_overlaps(
  node : UndoClockRange?,
  low : UInt64,
  high : UInt64,
  start : UInt64,
  end : UInt64,
) -> Bool {
  guard node is Some(node) else { return false }
  if node.count > 0 || (start <= low && high <= end) {
    return true
  }
  let middle = (low + high) / 2UL
  (start < middle && undo_range_overlaps(node.left, low, middle, start, end)) ||
  (end > middle && undo_range_overlaps(node.right, middle, high, start, end))
}

///|
fn UndoRetention::adjust(
  self : UndoRetention,
  ranges : Array[(UInt64, UInt32, UInt32)],
  change : Int32,
) -> Unit {
  for (client, start, end) in ranges {
    if start < end {
      match
        adjust_undo_range(
          self.clients.get(client),
          0UL,
          undo_clock_limit,
          start.to_uint64(),
          end.to_uint64(),
          change,
        ) {
        Some(root) => self.clients[client] = root
        None => self.clients.remove(client)
      }
    }
  }
}

///|
fn UndoRetention::overlaps(self : UndoRetention, item : Item) -> Bool {
  undo_range_overlaps(
    self.clients.get(item.id.client),
    0UL,
    undo_clock_limit,
    item.id.clock.to_uint64(),
    item.id.clock.to_uint64() + item.content.length().to_uint64(),
  )
}

///|
fn[M] StackItem::retain(self : StackItem[M], retention : UndoRetention) -> Unit {
  self.retention = Some(retention)
  retention.adjust(self.inserted, 1)
  retention.adjust(self.deleted, 1)
}

///|
fn[M] StackItem::release(self : StackItem[M]) -> Unit {
  if self.retention is Some(retention) {
    retention.adjust(self.inserted, -1)
    retention.adjust(self.deleted, -1)
    self.retention = None
  }
}

///|
fn[M] StackItem::replace_ranges(
  self : StackItem[M],
  inserted : Array[(UInt64, UInt32, UInt32)],
  deleted : Array[(UInt64, UInt32, UInt32)],
) -> Unit {
  let retention = self.retention
  self.release()
  self.inserted = inserted
  self.deleted = deleted
  if retention is Some(retention) {
    self.retain(retention)
  }
}

///|
fn Doc::in_undo_scope(self : Doc, scope : Set[Parent], parent : Parent) -> Bool {
  let mut current = parent
  while !scope.contains(current) {
    guard current is Nested(id) &&
      self.find(id) is Some({ parent: Some(owner), .. }) else {
      return false
    }
    current = owner
  }
  true
}

///|
fn[M] release_document_history(stack : Array[StackItem[M]], doc : Doc) -> Unit {
  let mut kept = 0
  for entry in stack {
    if entry.document.identity == doc.identity {
      entry.release()
    } else {
      stack[kept] = entry
      kept += 1
    }
  }
  stack.truncate(kept)
}
