///|
test "indexed rich edits and cursor identities match the linked sequence" {
  for offset_kind in [Utf16, Bytes] {
    for skip_gc in [false, true] {
      let a = Doc(client_id=1UL, offset_kind~, skip_gc~)
      let b = Doc(client_id=1UL, offset_kind~, skip_gc~)
      let peer = Doc(client_id=2UL, offset_kind~, skip_gc~)
      let indexed = a.get_or_insert_text("text")
      let plain = b.get_or_insert_text("text")
      let remote = peer.get_or_insert_text("text")
      for text in [indexed, plain] {
        text.insert(0, "old 🌙")
        text.remove_range(0, text.length())
      }
      indexed.index_positions()
      let mut seed = 419U
      fn choose(n : Int32) -> Int32 {
        seed = seed * 1664525U + 1013904223U
        ((seed >> 8) % n.reinterpret_as_uint()).reinterpret_as_int()
      }
      for step in 0..<360 {
        let boundaries = position_boundaries(indexed)
        let at = choose(boundaries.length())
        let start = boundaries[at]
        let end = boundaries[at + choose(boundaries.length() - at)]
        let marks = [("bold", if step % 3 == 0 { Bool(true) } else { Null })]
        match step % 8 {
          0 => {
            peer.apply_update_v1(a.encode_state_as_update_v1())
            remote.insert_with_attributes(start, "R", marks)
            let packet = peer.encode_state_as_update_v1(remote=a.state_vector())
            a.apply_update_v1(packet)
            b.apply_update_v1(packet)
          }
          1 | 4 => {
            indexed.remove_range(start, end - start)
            plain.remove_range(start, end - start)
          }
          2 | 5 => {
            indexed.format(start, end - start, marks)
            plain.format(start, end - start, marks)
          }
          _ => {
            let value = ["a", "xy", "世", "🌙", "é"][choose(5)]
            indexed.insert_with_attributes(start, value, marks)
            plain.insert_with_attributes(start, value, marks)
          }
        }
        assert_eq(a.encode_state_as_update_v1(), b.encode_state_as_update_v1())
        assert_eq(
          indexed.to_delta().map(TextChunk::to_json),
          plain.to_delta().map(TextChunk::to_json),
        )
        for offset in position_boundaries(indexed) {
          for assoc in [Before, After] {
            let actual = indexed.sticky_index(offset, assoc~)
            let expected = plain.sticky_index(offset, assoc~)
            assert_eq(
              actual.map(StickyIndex::encode_v1),
              expected.map(StickyIndex::encode_v1),
            )
            assert_eq(
              actual.bind(anchor => anchor.get_offset(a)),
              expected.bind(anchor => anchor.get_offset(b)),
            )
          }
        }
      }
    }
  }
}

///|
test "indexed projections read bounded runs, embeds, and inherited formatting" {
  let doc = Doc(client_id=1UL, skip_gc=false)
  let text = doc.get_or_insert_text("text")
  text.index_positions()
  text.insert_with_attributes(0, "abcd", [("bold", Bool(true))])
  text.insert_embed(4, Object([("marker", String("b"))]), attributes=[])
  text.insert(5, "efgh")
  let delta = text.to_delta_range(2, 7).map(TextChunk::to_json)
  assert_eq(delta, [
    { "insert": "cd", "attributes": { "bold": true } },
    { "insert": { "marker": "b" } },
    { "insert": "ef" },
  ])
  assert_eq(text.to_delta_range(4, 4).length(), 0)
  assert_eq(
    text.to_delta_range(0, text.length()).map(TextChunk::to_json),
    text.to_delta().map(TextChunk::to_json),
  )
}

///|
test "transaction bounds describe plain local remote and undo edits" {
  let a = Doc(client_id=1UL)
  let b = Doc(client_id=2UL)
  let text = a.get_or_insert_text("text")
  let peer = b.get_or_insert_text("text")
  text.insert(0, "abcdef")
  b.apply_update_v1(a.encode_state_as_update_v1())
  text.index_positions()
  let history : UndoManager[Unit] = UndoManager(clock=() => 100UL, tracked_origins=[
    b"editor",
  ])
  history.expand_scope(Text(text))
  let windows = []
  a.observe_after_transaction("bounds", txn => {
    windows.push(
      txn
      .text_change_bounds(text)
      .map(b => (b.start, b.before_end, b.after_end)),
    )
  })
  a.transact(
    _ => {
      text.remove_range(2, 2)
      text.insert(2, "X")
    },
    origin=b"editor",
  )
  assert_eq(windows.last(), Some(Some((2, 4, 3))))
  assert_true(history.undo())
  assert_eq(windows.last(), Some(Some((2, 3, 4))))
  peer.insert(5, "末")
  a.apply_update_v1(b.encode_state_as_update_v1(remote=a.state_vector()))
  assert_eq(windows.last(), Some(Some((5, 5, 6))))
  text.format(0, 2, [("bold", Bool(true))])
  assert_eq(windows.last(), Some(None))
}

///|
test "short and long runs of tombstones preserve formatted insertion origins" {
  let a = Doc(client_id=1UL, cleanup_formatting=false)
  let b = Doc(client_id=1UL, cleanup_formatting=false)
  let indexed = a.get_or_insert_text("text")
  let plain = b.get_or_insert_text("text")
  for text in [indexed, plain] {
    text.insert(0, "a")
    for i in 0..<100 {
      text.insert_embed(1, Integer(i.to_int64()))
      text.remove_range(1, 1)
    }
    text.insert_with_attributes(1, "b", [("b", Bool(true))])
  }
  indexed.index_positions()
  for text in [indexed, plain] {
    text.insert_with_attributes(1, "x", [("i", Bool(true))])
    text.insert_with_attributes(2, "y", [("b", Bool(true))])
  }
  assert_eq(a.encode_state_as_update_v1(), b.encode_state_as_update_v1())
  assert_eq(
    indexed.to_delta().map(TextChunk::to_json),
    plain.to_delta().map(TextChunk::to_json),
  )
}

///|
test "indexed deletions batch until positional reads and transaction commit" {
  let indexed_doc = Doc(client_id=1UL, skip_gc=false)
  let plain_doc = Doc(client_id=1UL, skip_gc=false)
  let indexed = indexed_doc.get_or_insert_text("text")
  let plain = plain_doc.get_or_insert_text("text")
  let bold = [("bold", Bool(true))]
  for text in [indexed, plain] {
    for _ in 0..<64 {
      text.insert_with_attributes(text.length(), "abcd", bold)
      text.insert_with_attributes(text.length(), "efgh", [])
    }
  }
  indexed.index_positions()
  let index = indexed_doc.branch(indexed.name).text_index.unwrap()
  let anchor = indexed.sticky_index(479, assoc=Before).unwrap()
  indexed_doc.transact(_ => {
    // End inside a formatted run to exercise a split after pending deletions.
    indexed.remove_range(0, 449)
    assert_true(index.pending_deletions)
    assert_eq(anchor.get_offset(indexed_doc).unwrap().index, 30)
    assert_false(index.pending_deletions)
    indexed.remove_range(0, 4)
    assert_true(index.pending_deletions)
    indexed.insert_with_attributes(2, "🌙", bold)
    assert_false(index.pending_deletions)
    indexed.remove_range(11, 24)
    assert_true(index.pending_deletions)
  })
  plain_doc.transact(_ => {
    plain.remove_range(0, 449)
    plain.remove_range(0, 4)
    plain.insert_with_attributes(2, "🌙", bold)
    plain.remove_range(11, 24)
  })
  assert_false(index.pending_deletions)
  let peer = Doc(client_id=2UL)
  peer.apply_update_v1(plain_doc.encode_state_as_update_v1())
  peer.get_or_insert_text("text").remove_range(6, 20)
  let remote = peer.encode_state_as_update_v2(remote=plain_doc.state_vector())
  indexed_doc.apply_update_v2(remote)
  plain_doc.apply_update_v2(remote)
  assert_false(index.pending_deletions)
  assert_eq(
    indexed_doc.encode_state_as_update_v1(),
    plain_doc.encode_state_as_update_v1(),
  )
  assert_eq(
    indexed_doc.encode_state_as_update_v2(),
    plain_doc.encode_state_as_update_v2(),
  )
  assert_eq(
    indexed.to_delta().map(TextChunk::to_json),
    plain.to_delta().map(TextChunk::to_json),
  )
}
