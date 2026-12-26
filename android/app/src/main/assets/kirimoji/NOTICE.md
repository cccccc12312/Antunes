# Notices

The code is MIT (see `LICENSE`). A model file made by `scripts/build-model.mjs` holds words and costs from
UniDic-mecab 2.1.2, taken here under its BSD licence, and must travel with this notice. Which words a small model
keeps, and how its classes of words are drawn, are decided partly by counting words in free text:

- Tatoeba's Japanese sentences (https://tatoeba.org), CC BY 2.0 FR.
- The first 41,943,040 bytes of the first part of the Japanese Wikipedia dump of 1 December 2026
  (https://dumps.wikimedia.org/jawiki/20261201/), by Wikipedia's contributors, CC BY-SA 4.0 and GFDL
  (https://dumps.wikimedia.org/legal.html).

Personal names and their readings in the models come from `@johnmorrisdotca/nanori` (its name tables, made from
Wikidata, CC0 1.0).

The everyday-text test in `compare/everyday/` is written for this project; its people, cities and stations are from
Wikidata (CC0 1.0).

Aozora Bunko's public-domain works (https://www.aozora.gr.jp, taken from the `globis-university/aozorabunko-clean`
collection, CC BY 4.0) were tried in Wikipedia's place (`SECOND=aozora`). The models do not use them.

`WIKIPEDIA=0` (see `scripts/model.sh`) makes models that count Tatoeba alone and take nothing from Wikipedia.

How often each word was seen is kept in the repository, in `counts/`, so that the models can be made again:
`tatoeba.json.gz` is made from Tatoeba's sentences (CC BY 2.0 FR, https://creativecommons.org/licenses/by/2.0/fr/) and
`wiki.json.gz` from the piece of Wikipedia named above (CC BY-SA 4.0, https://creativecommons.org/licenses/by-sa/4.0/),
and each is under the licence of its source. They are not in the package.

No sentence of Tatoeba or Wikipedia is in a model or in this repository: only the choice of dictionary words and the grouping of
their ids come from the counts.

## UniDic

```
Copyright (c) 2011-2013, The UniDic Consortium
All rights reserved.

Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions are
met:

 * Redistributions of source code must retain the above copyright
   notice, this list of conditions and the following disclaimer.

 * Redistributions in binary form must reproduce the above copyright
   notice, this list of conditions and the following disclaimer in the
   documentation and/or other materials provided with the
   distribution.

 * Neither the name of the UniDic Consortium nor the names of its
   contributors may be used to endorse or promote products derived
   from this software without specific prior written permission.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS
"AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT
LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR
A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT
OWNER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL,
SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT
LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE,
DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY
THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
(INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
```
