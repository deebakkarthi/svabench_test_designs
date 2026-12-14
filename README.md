# `svabench_test_designs`

Verilog designs for benchmarking SVA generation capabilities of Large Language
Models.  All the designs are from [Opencores](https://opencores.org/)
Specifically, they are all the Verilog designs that are
*[OpenCore Certified](https://opencores.org/projects?language=Verilog&certifiedProject=true)*.

## What does this mean?

- <https://opencores.org/howto/project>
- It means that these designs have been through some human quality control and
  can be assumed to be of reasonable quality.

Each design is placed under its own folder.

# Extraction
Run the following JS code in the console of
<https://opencores.org/projects?language=Verilog&certifiedProject=true>

``` js
const delay = (ms) => new Promise(resolve => setTimeout(resolve, ms));
elements = document.getElementsByClassName("toggle");

for (let i = 0; i < elements.length; i++) {
	elements[i].click();
	await delay(1);
}
```

After all the tabs are collapsed

```js
for(let element of document.querySelectorAll("tbody>tr")){
console.log(new URL(element.children[0].children[1].href)
	.pathname
	.split("/")
	.pop());
}
```

- `ecg`
- `pairing`
- `tiny_tate_bilinear_pairing`
- `xge_mac`
- `ethmac`
- `i2c`
- `sdcard_mass_storage_controller`
- `sockit_owm`
- `tiny_aes`
- `sha3`
- `reed_solomon_decoder`
- `sdr_ctrl`
- `hpdmc`
- `amber`
- `openmsp430`
- `or1k`
- `or2k`
- `minsoc`
- `vga_lcd`

Out of these we will remove `amber`, `or1k`, `or2k`, and `minsoc`

# Fetching the original files

You can use the `fetch.sh` script to fetch the unmodified design files. The
script fetches the files from <https://github.com/freecores> and places
them under `bench/`

# Benchmark structure
Each design will contain the following directories
```tree
<design>
`-- rtl/
|-- doc/
|-- <design>.f
|-- <design>_compile.f
|-- LICENSE
```

# `LICENSE`
All folders in this project have their own license. Hence the omission of a
top-level `LICENSE` file.

# Preprocessing

After the benchmarks were fetched, `claude` used `bench/PROMPT.md` to
preprocess the files.
