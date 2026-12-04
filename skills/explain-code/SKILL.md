---
name: explain-code
description: Explain code in plain words - what it does, what the problem or review comment says, what the fix does - with no pasted source. Use whenever the user asks to explain a review comment, what a function or file does, why code is wrong or failing, or how a fix resolves it, even mid-review.
---

# explain-code

When I ask you to explain something about code - a review comment, what a
function or file does, why something is wrong or failing, how a fix or a
proposed change resolves it - write the explanation this way, every time. It
needs no marker, and it holds in the middle of a review or any other task.

**Why.** I need the idea first and the code second. I cannot follow an
explanation that assumes I already know what the code is for, and I cannot
follow one where I have to dig the idea out of pasted source. Both have
happened: a 150-word reply that named the function, the helper it calls and
the reviewer's three asks as bullets; then a long one that quoted the comment,
the function's source, the test's source and the full proposed test, with
caveats after. I understood neither. The third, below, I did.

**Three parts, in this order, each under a short bold label:**

1. **What the code does.** What it is for, in plain words, before any detail.
   Show the data as a small plain-text picture - what goes in, what comes out,
   what is dropped or changed - in place of the source.
2. **What the problem is** (for a review comment: what the reviewer is
   saying). Tell it as a concrete story of what goes wrong: "if someone broke
   this tomorrow, the test would still pass". Restate each request in plain
   words and say why it is asked; the main one first, the smaller ones as
   short bullets.
3. **What the fix does.** Numbered steps, in words, each one tied to the part
   of the problem it answers.

Leave out a part that does not apply: "what does this function do" is part 1
alone, and may be short.

**Within that:**

- Use short sentences and everyday words. Name functions and fields in
  backticks, and say what each one is the first time it appears. Local
  variables and command flags stay out; say what they hold or do.
- Describe code in words. Quote a line or two only when the words cannot carry
  it; the function, the test and the fix are not pasted. I will ask for the
  code, or read the diff, once I have the idea.
- An odd-looking detail gets one sentence after the steps, saying why it is
  there. Caveats and side issues I do not need for the main point stay out.
- End by asking which part is still unclear, naming the two or three likely
  ones, so I can point at one.

**Size.** This is what depth 1 looks like for this kind of answer, with no
marker or with `~~1`: up to three labels, and about 300-500 words when all
three apply. The depth
ladder's "~150 words, no subheadings" (in the global instructions) is for
other replies; it has no room for the picture and the story, and is the first
reply I could not follow. `~~2` and
`~~3` keep this order and this plain start, then add their depth after it:
the mechanism, the real source with `file:line`, the edge cases. A small
question still gets a small answer.

The reply I understood, as the model. The subject is incidental - copy the
shape, not the content:

<example>
**What the function does**

An event in our content files is a big object: id, title, description, subtitle, region, start date, images, links, body, and so on. A card on the page needs only a few of those. `transformEventToCardSimpleProps` is the step in between: it takes the big event and returns a small object with just what the card needs.

```
event (big)                         card props (small)
-----------                         ------------------
id, title, images          --->     id, title, images, href, tag, ...
description, subtitle      --->     (dropped)
region, startDate, links   --->     (dropped)
```

**What Simi is saying**

The function exists to throw away the fields the card should not get. So the test should prove that it throws them away. Our current test does not. It only asks three questions about the result:

- is `href` right?
- is `title` right?
- does the tag say "Event"?

It never looks at the rest of the result. So if someone broke the function tomorrow and `region` or `description` started leaking onto the card, all three answers would still be right and the test would still pass. The test does not check the function's main job.

Simi's fix for that is "precise output equality": instead of asking three questions, write down the complete object we expect back and say "the result must be exactly this". Then any extra field makes the test fail.

Simi's other two requests are smaller:

- **Optional fields left out:** description and subtitle are optional on an event. Also run the function on an event that doesn't have them, to show it still works.
- **`isLatest` true and falsy:** when `isLatest` is true the card's tag says "Active", otherwise it says "Event". We only test true. Simi wants the "not true" side tested as well.

**What my resolution does**

1. I make two sample events. One has only the required fields. The other has everything, including all the fields that should be dropped.
2. I write down, once, the full card object we expect (`cardProps`).
3. Test 1: give the function the everything-event and require the result to equal `cardProps` exactly. This is the "nothing leaks" proof.
4. Test 2: give it the required-only event and require the same `cardProps`. This is the "optional fields left out" case.
5. Test 3: set `isLatest: true` and require the same object but with the tag "Active". The everything-event has `isLatest: false` and the required-only event has no `isLatest`, so tests 1 and 2 already cover the falsy side.

The `createElement(AppImage, ...)` lines look odd but are just part of step 2. The real result contains two image elements, so the expected object has to contain the same two image elements, or "exactly equal" would fail.

Which part is still unclear: why the old test is too weak, or how the new test proves the dropping?
</example>

For a bug, part 2 is the story of the one input that goes wrong and what I
would see; for an error, what the program was trying to do when it stopped.
