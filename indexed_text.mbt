///|
// Opt-in index over the physical sequence. Subtree lengths locate visible
// offsets, while the last value for each formatting key summarizes a prefix.
// Nodes link by ID so maintaining parent pointers cannot introduce cycles.
priv struct TextIndexNode {
  item : Item
  priority : UInt64
  mut parent : Id?
  mut left : Id?
  mut right : Id?
  mut size : Int32
  mut height : Int32
  mut live : Int32
  mut length : Int32
  mut formats : Array[(String, Any)]
  mut dirty : Bool
}

///|
priv struct TextIndex {
  byte_offsets : Bool
  nodes : Map[Id, TextIndexNode]
  mut root : Id?
  mut pending_deletions : Bool
}

///|
fn text_index_priority(id : Id) -> UInt64 {
  let x = id.client ^ (id.clock.to_uint64() * 0x9e3779b97f4a7c15UL)
  let x = (x ^ (x >> 30)) * 0xbf58476d1ce4e5b9UL
  let x = (x ^ (x >> 27)) * 0x94d049bb133111ebUL
  x ^ (x >> 31)
}

///|
fn TextIndex::node(self : TextIndex, node : Id?) -> TextIndexNode? {
  node.map(id => self.nodes[id])
}

///|
fn TextIndex::size(self : TextIndex, node : Id?) -> Int32 {
  self.node(node).map(n => n.size).unwrap_or(0)
}

///|
fn TextIndex::length(self : TextIndex, node : Id?) -> Int32 {
  self.node(node).map(n => n.length).unwrap_or(0)
}

///|
fn TextIndex::weight(self : TextIndex, item : Item) -> Int32 {
  if item.deleted {
    0
  } else if self.byte_offsets && item.content is Characters(text) {
    text.utf8_length
  } else {
    item.content.visible_length()
  }
}

///|
fn TextIndex::refresh(self : TextIndex, node : TextIndexNode) -> Unit {
  let left = self.node(node.left)
  let right = self.node(node.right)
  node.size = 1 +
    left.map(n => n.size).unwrap_or(0) +
    right.map(n => n.size).unwrap_or(0)
  node.height = 1 +
    left
    .map(n => n.height)
    .unwrap_or(0)
    .max(right.map(n => n.height).unwrap_or(0))
  node.live = (if node.item.deleted { 0 } else { 1 }) +
    left.map(n => n.live).unwrap_or(0) +
    right.map(n => n.live).unwrap_or(0)
  node.length = self.weight(node.item) +
    left.map(n => n.length).unwrap_or(0) +
    right.map(n => n.length).unwrap_or(0)
  let earlier = left.map(n => n.formats).unwrap_or([])
  let later = right.map(n => n.formats).unwrap_or([])
  node.formats = if !node.item.deleted &&
    node.item.content is Format(key, value) {
    Map::from_array([..earlier, (key, value), ..later]).to_array()
  } else if earlier.is_empty() {
    later
  } else if later.is_empty() {
    earlier
  } else {
    Map::from_array([..earlier, ..later]).to_array()
  }
}

///|
fn TextIndex::link(self : TextIndex, node : TextIndexNode) -> Unit {
  for child in [node.left, node.right] {
    if self.node(child) is Some(child) {
      child.parent = Some(node.item.id)
    }
  }
  self.refresh(node)
}

///|
fn TextIndex::merge(self : TextIndex, left : Id?, right : Id?) -> Id? {
  guard self.node(left) is Some(a) else { return right }
  guard self.node(right) is Some(b) else { return left }
  if a.priority >= b.priority {
    a.right = self.merge(a.right, right)
    self.link(a)
    left
  } else {
    b.left = self.merge(left, b.left)
    self.link(b)
    right
  }
}

///|
fn TextIndex::split(self : TextIndex, root : Id?, count : Int32) -> (Id?, Id?) {
  guard self.node(root) is Some(node) else { return (None, None) }
  let left_size = self.size(node.left)
  if count <= left_size {
    let (prefix, suffix) = self.split(node.left, count)
    node.left = suffix
    self.link(node)
    (prefix, root)
  } else {
    let (prefix, suffix) = self.split(node.right, count - left_size - 1)
    node.right = prefix
    self.link(node)
    (root, suffix)
  }
}

///|
fn TextIndex::preceding(self : TextIndex, id : Id) -> (Int32, Int32) {
  let mut node = self.nodes[id]
  let mut rank = self.size(node.left)
  let mut offset = self.length(node.left)
  while self.node(node.parent) is Some(parent) {
    if parent.right == Some(node.item.id) {
      rank += self.size(parent.left) + 1
      offset += self.length(parent.left) + self.weight(parent.item)
    }
    node = parent
  }
  (rank, offset)
}

///|
fn TextIndex::set_root(self : TextIndex, root : Id?) -> Unit {
  self.root = root
  if self.node(root) is Some(node) {
    node.parent = None
  }
}

///|
fn TextIndex::insert(self : TextIndex, item : Item) -> Unit {
  self.flush_deletions()
  let rank = match item.left {
    Some(left) => self.preceding(left).0 + 1
    None => 0
  }
  let node : TextIndexNode = {
    item,
    priority: text_index_priority(item.id),
    parent: None,
    left: None,
    right: None,
    size: 1,
    height: 1,
    live: 0,
    length: 0,
    formats: [],
    dirty: false,
  }
  self.nodes[item.id] = node
  self.refresh(node)
  let (prefix, suffix) = self.split(self.root, rank)
  self.set_root(self.merge(self.merge(prefix, Some(item.id)), suffix))
}

///|
fn TextIndex::update(self : TextIndex, item : Item) -> Unit {
  self.flush_deletions()
  let mut cursor = self.nodes.get(item.id)
  while cursor is Some(node) {
    self.refresh(node)
    cursor = self.node(node.parent)
  }
}

///|
// Deletion changes summaries without moving nodes. Stop at the first
// invalidated ancestor so nearby deletions can share their refresh work.
fn TextIndex::invalidate_deleted(self : TextIndex, item : Item) -> Bool {
  let mut cursor = self.nodes.get(item.id)
  while cursor is Some(node) && !node.dirty {
    node.dirty = true
    if node.parent is None {
      self.pending_deletions = true
      return true
    }
    cursor = self.node(node.parent)
  }
  false
}

///|
fn TextIndex::refresh_dirty(self : TextIndex, id : Id?) -> Unit {
  guard self.node(id) is Some(node) && node.dirty else { return }
  self.refresh_dirty(node.left)
  self.refresh_dirty(node.right)
  self.refresh(node)
  node.dirty = false
}

///|
fn TextIndex::flush_deletions(self : TextIndex) -> Unit {
  if self.pending_deletions {
    self.refresh_dirty(self.root)
    self.pending_deletions = false
  }
}

///|
// Read through here before using cached lengths or attributes. Positional
// reads inside a transaction must see every deletion made before the read.
fn Branch::read_text_index(self : Branch) -> TextIndex? {
  if self.text_index is Some(index) {
    index.flush_deletions()
  }
  self.text_index
}

///|
fn TextIndex::remove(self : TextIndex, id : Id) -> Unit {
  self.flush_deletions()
  let (rank, _) = self.preceding(id)
  let (prefix, tail) = self.split(self.root, rank)
  let (_, suffix) = self.split(tail, 1)
  self.nodes.remove(id)
  self.set_root(self.merge(prefix, suffix))
}

///|
/// Index the visible offsets and formatting prefixes of this text sequence.
/// Existing replicas and updates use the same clocks and encoding.
pub fn Text::index_positions(self : Text) -> Unit {
  let branch = self.doc.branch(self.name)
  if branch.text_index is Some(_) {
    return
  }
  let index : TextIndex = {
    byte_offsets: self.doc.offset_kind() == Bytes,
    nodes: Map([]),
    root: None,
    pending_deletions: false,
  }
  let mut cursor = branch.head
  while cursor is Some(id) {
    let item = self.doc.items[id]
    index.insert(item)
    if !index.has_bounded_height() {
      return
    }
    cursor = item.right
  }
  branch.text_index = Some(index)
}

///|
// Bound recursion even when untrusted IDs happen to yield poor priorities.
fn TextIndex::has_bounded_height(self : TextIndex) -> Bool {
  self.node(self.root).map(node => node.height <= 96).unwrap_or(true)
}

///|
fn Branch::index_insert(self : Branch, item : Item) -> Unit {
  if self.text_index is Some(index) {
    index.insert(item)
    if !index.has_bounded_height() {
      self.text_index = None
    }
  }
}

///|
fn TextIndex::first_live(self : TextIndex, root : Id?, start : Int32) -> Item? {
  guard self.node(root) is Some(node) && node.live > 0 && start < node.size else {
    return None
  }
  let left_size = self.size(node.left)
  if start < left_size && self.first_live(node.left, start) is Some(item) {
    return Some(item)
  }
  if start <= left_size && !node.item.deleted {
    return Some(node.item)
  }
  self.first_live(node.right, (start - left_size - 1).max(0))
}

///|
fn TextIndex::last_item(self : TextIndex) -> Id? {
  let mut cursor = self.root
  while self.node(cursor) is Some(node) && node.right is Some(_) {
    cursor = node.right
  }
  cursor
}

///|
fn TextIndex::seek(
  self : TextIndex,
  offset : Int32,
  attrs : Map[String, Any],
) -> (Item, Int32) {
  let mut remaining = offset
  let mut cursor = self.root
  while self.node(cursor) is Some(node) {
    let left = self.node(node.left)
    let before = left.map(n => n.length).unwrap_or(0)
    if remaining < before {
      cursor = node.left
      continue
    }
    if left is Some(left) {
      for (key, value) in left.formats {
        update_attribute(attrs, key, value)
      }
    }
    remaining -= before
    let length = self.weight(node.item)
    if remaining < length {
      return (node.item, remaining)
    }
    remaining -= length
    if !node.item.deleted && node.item.content is Format(key, value) {
      update_attribute(attrs, key, value)
    }
    cursor = node.right
  }
  abort("text index out of bounds")
}

///|
fn TextIndex::walk_range(
  self : TextIndex,
  root : Id?,
  offset : Int32,
  start : Int32,
  end : Int32,
  formats : (Array[(String, Any)]) -> Unit,
  visit : (Item, Int32, Int32) -> Unit,
) -> Unit {
  guard offset < end && self.node(root) is Some(node) else { return }
  if node.length == 0 || offset + node.length <= start {
    if !node.formats.is_empty() {
      formats(node.formats)
    }
    return
  }
  self.walk_range(node.left, offset, start, end, formats, visit)
  let item_offset = offset + self.length(node.left)
  let length = self.weight(node.item)
  if item_offset < end && !node.item.deleted {
    if node.item.content is Format(key, value) {
      formats([(key, value)])
    } else if length > 0 && item_offset + length > start {
      visit(
        node.item,
        (start - item_offset).max(0),
        (end - item_offset).min(length),
      )
    }
  }
  self.walk_range(node.right, item_offset + length, start, end, formats, visit)
}

///|
fn Text::indexed_delta(
  self : Text,
  index : TextIndex?,
  start : Int32,
  end : Int32,
) -> Array[TextChunk] {
  let result : Array[TextChunk] = []
  let attrs : Map[String, Any] = Map([])
  let mut merge_text = false
  if start == end {
    return result
  }
  fn formats(changes : Array[(String, Any)]) {
    merge_text = false
    for (key, value) in changes {
      update_attribute(attrs, key, value)
    }
  }
  fn visit(item : Item, start : Int32, end : Int32) {
    let output : Out? = match item.content {
      Characters(text) => {
        let start = item.content.block_offset(start, self.doc)
        let end = item.content.block_offset(end, self.doc)
        Some(Value(String(text.slice(start, end).text())))
      }
      Embed(value) => Some(Value(value))
      Shared(kind) => Some(self.doc.shared_output(item.id, kind))
      _ => None
    }
    if output is Some(insert) {
      let attributes = ReadOnlyArray::from_array(sorted_attributes(attrs)[:])
      if merge_text &&
        item.content is Characters(_) &&
        insert is Value(String(s)) &&
        result.last() is Some(previous) &&
        previous.insert is Value(String(prefix)) &&
        previous.attributes == attributes {
        result[result.length() - 1] = {
          insert: Value(String(prefix + s)),
          attributes,
        }
      } else {
        result.push({ insert, attributes, })
      }
      merge_text = item.content is Characters(_)
    }
  }
  if index is Some(index) {
    index.walk_range(index.root, 0, start, end, formats, visit)
  } else {
    let mut offset = 0
    let mut cursor = self.doc.branch(self.name).head
    while offset < end && cursor is Some(id) {
      let item = self.doc.items[id]
      if !item.deleted {
        if item.content is Format(key, value) {
          formats([(key, value)])
        } else {
          let length = item.content.offset_length(self.doc)
          if offset + length > start && length > 0 {
            visit(item, (start - offset).max(0), (end - offset).min(length))
          }
          offset += length
        }
      }
      cursor = item.right
    }
  }
  result
}

///|
/// Read rich text in half-open visible offsets. The range uses this document's
/// offset kind. Like other text operations, byte offsets must fall on UTF-8
/// boundaries. A range can be read without changing CRDT clocks or items.
pub fn Text::to_delta_range(
  self : Text,
  start : Int32,
  end : Int32,
) -> Array[TextChunk] {
  guard start >= 0 && start <= end && end <= self.length() else {
    abort("text range out of bounds")
  }
  let index = self.doc.branch(self.name).read_text_index()
  self.indexed_delta(index, start, end)
}

///|
/// The text-only replacement window of an active transaction, in visible
/// offsets. Both endpoints are exclusive in their respective revisions.
pub(all) struct TextChangeBounds {
  start : Int32
  before_end : Int32
  after_end : Int32
}

///|
/// Read a text-only change after a transaction's mutations and before
/// compaction (for example, from an after-transaction observer). Returns None
/// if indexing is unavailable or formats/embeds require a general refresh.
/// An unchanged text returns an empty window at offset zero.
pub fn Transaction::text_change_bounds(
  self : Transaction,
  text : Text,
) -> TextChangeBounds? {
  guard !self.closed &&
    self.document.identity == text.doc.identity &&
    self.document.branch(text.name).read_text_index() is Some(index) else {
    return None
  }
  let seen : Set[Id] = Set([])
  let mut start = 0x7fff_ffff
  let mut end = 0
  let mut inserted = 0
  let mut deleted = 0
  for (client, low, high) in self.added + self.removed {
    let blocks = self.document.clients.get(client).unwrap_or([])
    for i in first_block_after(blocks, low)..<blocks.length() {
      let item = blocks[i]
      if item.id.clock >= high {
        break
      }
      if item.parent != Some(text.name) ||
        item.parent_sub is Some(_) ||
        seen.contains(item.id) {
        continue
      }
      let stop = item.id.clock + item.content.length().reinterpret_as_uint()
      if item.id.clock < low || stop > high {
        return None
      }
      seen.insert(item.id)
      let added = contains_id_range(self.added, item.id)
      if added && item.deleted {
        continue
      }
      guard item.content is Characters(_) else { return None }
      let (_, offset) = index.preceding(item.id)
      let length = item.content.offset_length(self.document)
      start = start.min(offset)
      if item.deleted {
        deleted += length
        end = end.max(offset)
      } else {
        inserted += length
        end = end.max(offset + length)
      }
    }
  }
  if start == 0x7fff_ffff {
    Some({ start: 0, before_end: 0, after_end: 0, })
  } else {
    Some({ start, before_end: end - inserted + deleted, after_end: end, })
  }
}
