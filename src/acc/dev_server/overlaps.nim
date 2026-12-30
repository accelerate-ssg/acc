## What `acc dev` says about content files that set the same value: every
## overlap after the first build, and after a rebuild only those that are new
## and those that are gone, so an unchanged one is not repeated.

import std/[sets, tables]

import ../../accelerate

type
  OverlapReport* = object
    known: OrderedTable[string, ContentOverlap]
      ## What has been reported and is not gone, by its message.

  OverlapMessage* = object
    warning*: bool  ## a new overlap; otherwise one that is gone
    text*: string

proc gone_message(overlap: ContentOverlap, root: string): string =
  var names: seq[string]
  for file in overlap.files: names.add(file.site_relative(root))
  var listed = ""
  for i, name in names:
    if i > 0: listed.add(if i == names.len - 1: " and " else: ", ")
    listed.add(name)
  listed & (if names.len == 2: " no longer both set " else: " no longer all set ") &
    overlap.path

proc update*(report: var OverlapReport, found: ContentOverlaps,
             loaded: openArray[string], root: string): seq[OverlapMessage] =
  ## What to say about what a build left. An overlap reported before that is
  ## not found now is gone, unless it was merged in place and one of its files,
  ## all still loaded, was loaded again by a build that loads only changed
  ## content: the context no longer records that, so it is kept as it was,
  ## without a word.
  let
    unseen = found.unseen.toHashSet
    loaded = loaded.toHashSet
  var now = initOrderedTable[string, ContentOverlap]()
  for overlap in found.overlaps: now[overlap.describe(root)] = overlap
  var kept = initOrderedTable[string, ContentOverlap]()
  for text, overlap in report.known:
    if text in now:
      kept[text] = overlap
      continue
    var unknown = false
    var removed = false
    for file in overlap.files:
      if file notin loaded: removed = true
      elif file in unseen: unknown = true
    if overlap.in_place and unknown and not removed: kept[text] = overlap
    else: result.add(OverlapMessage(text: overlap.gone_message(root)))
  for text, overlap in now:
    if text notin kept:
      kept[text] = overlap
      result.add(OverlapMessage(warning: true, text: text))
  report.known = kept
