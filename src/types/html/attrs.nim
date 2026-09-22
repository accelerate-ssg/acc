## The attribute vocabulary, classified the same way as tags.
##
## Attributes differ from tags in one way that matters here: the ones
## acc cares most about are `data-accelerate*`, which are not standard
## HTML. So this vocabulary is the standard attributes plus acc's own,
## and the prefix families `data-` and `aria-` catch the rest.
##
## The point is less speed than definition. A pass that says it rewrites
## `UrlAttrs` is saying something a hardcoded list of three names quietly
## gets wrong: `poster`, `action`, `cite` and `data` carry URLs too.

import std/strutils

type
  AttrKind* = enum
    attrUnknown = 0     ## reserved: marks an empty slot in the hash table
    attrCustom          ## anything we do not know
    attrDataPrefix      ## some other data-* attribute
    attrAriaPrefix      ## some aria-* attribute
    attrAccelerateOther ## a data-accelerate-* we have not named yet
    # acc's own vocabulary
    attrAccelerate, attrAccelerateField, attrAccelerateItem,
    attrAccelerateSlot, attrAccelerateChrome
    # standard HTML
    attrAccept, attrAcceptCharset, attrAccesskey, attrAction, attrAllow,
    attrAlt, attrAsync, attrAutocapitalize, attrAutocomplete, attrAutofocus,
    attrAutoplay, attrBackground, attrCharset, attrChecked, attrCite,
    attrClass, attrCols, attrColspan, attrContent, attrContenteditable,
    attrControls, attrCoords, attrCrossorigin, attrDataAttr, attrDatetime,
    attrDecoding, attrDefault, attrDefer, attrDir, attrDisabled,
    attrDownload, attrDraggable, attrEnctype, attrEnterkeyhint, attrFor,
    attrForm, attrFormaction, attrHeaders, attrHeight, attrHidden,
    attrHigh, attrHref, attrHreflang, attrHttpEquiv, attrId, attrInert,
    attrInputmode, attrIntegrity, attrIs, attrIsmap, attrItemid,
    attrItemprop, attrItemref, attrItemscope, attrItemtype, attrKind,
    attrLabel, attrLang, attrList, attrLoading, attrLoop, attrLow,
    attrManifest, attrMax, attrMaxlength, attrMedia, attrMethod, attrMin,
    attrMinlength, attrMultiple, attrMuted, attrName, attrNomodule,
    attrNovalidate, attrOpen, attrOptimum, attrPattern, attrPing,
    attrPlaceholder, attrPlaysinline, attrPopover, attrPoster, attrPreload,
    attrReadonly, attrReferrerpolicy, attrRel, attrRequired, attrReversed,
    attrRows, attrRowspan, attrSandbox, attrScope, attrSelected, attrShape,
    attrSize, attrSizes, attrSlot, attrSpan, attrSpellcheck, attrSrc,
    attrSrcdoc, attrSrclang, attrSrcset, attrStart, attrStep, attrStyle,
    attrTabindex, attrTarget, attrTitle, attrTranslate, attrType,
    attrUsemap, attrValue, attrWidth, attrWrap

const
  ## Everything the editor puts on a page, in one bit test. The catch-all
  ## member means an attribute added to the editor later is still found.
  AccelerateAttrs* = {attrAccelerate, attrAccelerateField,
    attrAccelerateItem, attrAccelerateSlot, attrAccelerateChrome,
    attrAccelerateOther}

  ## Attributes whose value is, or contains, a URL a hasher may rewrite.
  UrlAttrs* = {attrAction, attrBackground, attrCite, attrDataAttr,
    attrFormaction, attrHref, attrManifest, attrPing, attrPoster,
    attrSrc, attrSrcset, attrItemid, attrItemtype}

  ## The value is a comma-separated candidate list with descriptors, not
  ## a bare URL. Looking the whole value up in a table never matches, so
  ## these have to be parsed rather than compared.
  UrlListAttrs* = {attrSrcset}

  attr_name_of* = block:
    var a: array[AttrKind, string]
    for k in AttrKind:
      var n = $k
      if n.startsWith("attr"): n = n[4 .. ^1]
      a[k] = n.toLowerAscii
    # The names the enum spelling cannot carry.
    a[attrAcceptCharset] = "accept-charset"
    a[attrHttpEquiv] = "http-equiv"
    a[attrDataAttr] = "data"
    a[attrAccelerate] = "data-accelerate"
    a[attrAccelerateField] = "data-accelerate-field"
    a[attrAccelerateItem] = "data-accelerate-item"
    a[attrAccelerateSlot] = "data-accelerate-slot"
    a[attrAccelerateChrome] = "data-accelerate-chrome"
    a

  ## Kinds that are classifications rather than literal names, so they
  ## never go into the lookup table.
  synthetic = {attrUnknown, attrCustom, attrDataPrefix, attrAriaPrefix,
    attrAccelerateOther}

  ## Computed, not guessed. data-accelerate-chrome is twenty-two
  ## characters; a literal here is how you silently misclassify it.
  max_name_len* = block:
    var m = 0
    for k in AttrKind:
      if k notin synthetic and attr_name_of[k].len > m: m = attr_name_of[k].len
    m

  table_bits = 9
  table_size = 1 shl table_bits
  table_mask = table_size - 1

proc fnv_lower(s: string): uint32 =
  result = 2166136261'u32
  for c in s:
    result = (result xor uint32(c.toLowerAscii.byte)) * 16777619'u32

const attr_buckets = block:
  var b: array[table_size, AttrKind]
  for k in AttrKind:
    if k in synthetic: continue
    var i = int(fnv_lower(attr_name_of[k])) and table_mask
    while b[i] != attrUnknown:
      i = (i + 1) and table_mask
    b[i] = k
  b

proc span_eq_ci(src: string, start, length: int, lit: string): bool {.inline.} =
  if length != lit.len: return false
  for k in 0 ..< length:
    if src[start + k].toLowerAscii != lit[k]: return false
  true

proc span_starts_ci(src: string, start, length: int, lit: string): bool {.inline.} =
  if length < lit.len: return false
  for k in 0 ..< lit.len:
    if src[start + k].toLowerAscii != lit[k]: return false
  true

proc attr_of*(src: string, start, length: int): AttrKind =
  ## Exact match first, since nearly every attribute on a page is a name
  ## we know. Only a miss pays for the prefix tests.
  if length == 0: return attrCustom
  if length <= max_name_len:
    var h = 2166136261'u32
    for k in start ..< start + length:
      h = (h xor uint32(src[k].toLowerAscii.byte)) * 16777619'u32
    var i = int(h) and table_mask
    while true:
      let k = attr_buckets[i]
      if k == attrUnknown: break
      if span_eq_ci(src, start, length, attr_name_of[k]): return k
      i = (i + 1) and table_mask
  if span_starts_ci(src, start, length, "data-accelerate-"):
    return attrAccelerateOther
  if span_starts_ci(src, start, length, "data-"): return attrDataPrefix
  if span_starts_ci(src, start, length, "aria-"): return attrAriaPrefix
  attrCustom

when isMainModule:
  import std/unittest

  suite "attr_of":
    test "resolves every named attribute":
      for k in AttrKind:
        if k in synthetic: continue
        let n = attr_name_of[k]
        check attr_of(n, 0, n.len) == k

    test "handles the hyphenated names":
      check attr_of("accept-charset", 0, 14) == attrAcceptCharset
      check attr_of("http-equiv", 0, 10) == attrHttpEquiv

    test "separates acc's data attributes from other data attributes":
      check attr_of("data-accelerate", 0, 15) == attrAccelerate
      check attr_of("data-accelerate-field", 0, 21) == attrAccelerateField
      check attr_of("data-accelerate-chrome", 0, 22) == attrAccelerateChrome
      check attr_of("data-accelerate-future", 0, 22) == attrAccelerateOther
      check attr_of("data-turbo", 0, 10) == attrDataPrefix
      check attr_of("data", 0, 4) == attrDataAttr

    test "recognises aria and anything else":
      check attr_of("aria-label", 0, 10) == attrAriaPrefix
      check attr_of("whatever", 0, 8) == attrCustom

    test "is case insensitive":
      check attr_of("HREF", 0, 4) == attrHref
      check attr_of("SrcSet", 0, 6) == attrSrcset

    test "the sets say what a pass means":
      check attrAccelerateField in AccelerateAttrs
      check attrAccelerateOther in AccelerateAttrs
      check attrDataPrefix notin AccelerateAttrs
      check attrSrc in UrlAttrs
      check attrClass notin UrlAttrs
      check attrSrcset in UrlListAttrs
      # The three names a hand-rolled check would have stopped at.
      for missed in [attrPoster, attrAction, attrCite, attrDataAttr]:
        check missed in UrlAttrs
