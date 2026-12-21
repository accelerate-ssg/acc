## The HTML tag vocabulary, and a span-to-enum lookup that never allocates.
##
## Classifying a tag name once, at parse time, turns every later question
## about it into a set membership test. That matters twice over: the hot
## loops in serialization stop doing string compares, and the parser can
## know which elements are void, which is what keeps a parent chain
## honest. An element with no end tag must never join the open-element
## stack, and nothing but the name can tell you that.

import std/strutils

type
  TagKind* = enum
    tagUnknown = 0   ## reserved: marks an empty slot in the hash table
    tagCustom        ## a name that is not a standard HTML element
    tagA, tagAbbr, tagAddress, tagArea, tagArticle, tagAside, tagAudio,
    tagB, tagBase, tagBdi, tagBdo, tagBlockquote, tagBody, tagBr, tagButton,
    tagCanvas, tagCaption, tagCite, tagCode, tagCol, tagColgroup,
    tagData, tagDatalist, tagDd, tagDel, tagDetails, tagDfn, tagDialog,
    tagDiv, tagDl, tagDt, tagEm, tagEmbed, tagFieldset, tagFigcaption,
    tagFigure, tagFooter, tagForm, tagH1, tagH2, tagH3, tagH4, tagH5, tagH6,
    tagHead, tagHeader, tagHgroup, tagHr, tagHtml, tagI, tagIframe, tagImg,
    tagInput, tagIns, tagKbd, tagLabel, tagLegend, tagLi, tagLink, tagMain,
    tagMap, tagMark, tagMenu, tagMeta, tagMeter, tagNav, tagNoscript,
    tagObject, tagOl, tagOptgroup, tagOption, tagOutput, tagP, tagParam,
    tagPicture, tagPre, tagProgress, tagQ, tagRp, tagRt, tagRuby, tagS,
    tagSamp, tagScript, tagSearch, tagSection, tagSelect, tagSlot, tagSmall,
    tagSource, tagSpan, tagStrong, tagStyle, tagSub, tagSummary, tagSup,
    tagTable, tagTbody, tagTd, tagTemplate, tagTextarea, tagTfoot, tagTh,
    tagThead, tagTime, tagTitle, tagTr, tagTrack, tagU, tagUl, tagVar,
    tagVideo, tagWbr

const
  ## No end tag, ever. Pushing one of these onto the open-element stack
  ## is what corrupts a parent chain for the rest of a document.
  VoidTags* = {tagArea, tagBase, tagBr, tagCol, tagEmbed, tagHr, tagImg,
    tagInput, tagLink, tagMeta, tagParam, tagSource, tagTrack, tagWbr}

  ## Contents are not markup; copy them through untouched.
  RawTextTags* = {tagScript, tagStyle}

  ## Whitespace inside is significant.
  PreserveTags* = {tagPre, tagTextarea}

  ## Whitespace next to these separates inline boxes and is load-bearing,
  ## so a minifier may not simply drop it.
  InlineTags* = {tagA, tagAbbr, tagB, tagBdi, tagBdo, tagBr, tagButton,
    tagCite, tagCode, tagData, tagDel, tagDfn, tagEm, tagI, tagImg,
    tagInput, tagIns, tagKbd, tagLabel, tagMap, tagMark, tagOutput,
    tagPicture, tagQ, tagS, tagSamp, tagSelect, tagSmall, tagSpan,
    tagStrong, tagSub, tagSup, tagTextarea, tagTime, tagU, tagVar, tagWbr}

  tag_name_of* = block:
    ## "tagBlockquote" -> "blockquote". Every HTML element name is lower
    ## ASCII, so stripping the prefix and lowercasing is exact.
    var a: array[TagKind, string]
    for t in TagKind:
      var n = $t
      if n.startsWith("tag"): n = n[3 .. ^1]
      a[t] = n.toLowerAscii
    a

  ## Computed, not guessed: a name longer than this cannot be one we
  ## know, so it skips the hash entirely. blockquote and figcaption are
  ## both exactly ten characters, which leaves a literal no margin.
  max_name_len* = block:
    var m = 0
    for t in TagKind:
      if tag_name_of[t].len > m: m = tag_name_of[t].len
    m

  table_bits = 9
  table_size = 1 shl table_bits
  table_mask = table_size - 1

proc fnv_lower(s: string): uint32 =
  result = 2166136261'u32
  for c in s:
    result = (result xor uint32(c.toLowerAscii.byte)) * 16777619'u32

const tag_buckets = block:
  ## Open addressing, built at compile time. tagUnknown marks empty.
  var b: array[table_size, TagKind]
  for t in TagKind:
    if t in {tagUnknown, tagCustom}: continue
    var i = int(fnv_lower(tag_name_of[t])) and table_mask
    while b[i] != tagUnknown:
      i = (i + 1) and table_mask
    b[i] = t
  b

proc fold*(c: char): uint8 {.inline.} =
  ## An ASCII letter in lower case, anything else as it is, without a
  ## branch. Every byte of every name on a page goes through this.
  let b = c.uint8
  b or (uint8(b - 65 < 26) shl 5)

# Unchecked in a release build, checked in every other: see `tokenize`.
{.push checks: not (defined(release) or defined(danger)).}

proc span_eq_ci*(src: string, start, length: int, lit: string): bool {.inline.} =
  ## Compare a slice of `src` against a literal without building a string.
  if length != lit.len: return false
  for k in 0 ..< length:
    if fold(src[start + k]) != lit[k].byte: return false
  true

proc tag_of*(src: string, start, length: int): TagKind =
  ## One hash over the name bytes, then probe. No string is allocated.
  if length == 0 or length > max_name_len: return tagCustom
  var h = 2166136261'u32
  for k in start ..< start + length:
    h = (h xor uint32(fold(src[k]))) * 16777619'u32
  var i = int(h) and table_mask
  while true:
    let t = tag_buckets[i]
    if t == tagUnknown: return tagCustom
    if span_eq_ci(src, start, length, tag_name_of[t]): return t
    i = (i + 1) and table_mask

{.pop.}

when isMainModule:
  import std/unittest

  suite "fold":
    test "agrees with toLowerAscii on every byte":
      for c in char.low .. char.high:
        check fold(c) == c.toLowerAscii.byte

  suite "tag_of":
    test "resolves every standard element":
      for t in TagKind:
        if t in {tagUnknown, tagCustom}: continue
        let n = tag_name_of[t]
        check tag_of(n, 0, n.len) == t

    test "is case insensitive":
      check tag_of("DIV", 0, 3) == tagDiv
      check tag_of("Section", 0, 7) == tagSection

    test "reports anything else as custom":
      check tag_of("my-widget", 0, 9) == tagCustom
      check tag_of("acc-hero", 0, 8) == tagCustom
      check tag_of("", 0, 0) == tagCustom

    test "the longest name still resolves":
      # The guard against a hardcoded cutoff: both of these are exactly
      # max_name_len, so an off-by-one sends them to tagCustom.
      check tag_of("blockquote", 0, 10) == tagBlockquote
      check tag_of("figcaption", 0, 10) == tagFigcaption

    test "classifies by set":
      check tagImg in VoidTags
      check tagDiv notin VoidTags
      check tagPre in PreserveTags
      check tagSpan in InlineTags
      check tagSection notin InlineTags
