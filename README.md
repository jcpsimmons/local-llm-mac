# Local LLM setup for Mac

Companion repository for the local LLM Mac walkthrough by Dr. Josh C. Simmons.

To run an open model locally on a Mac and actually let it do work on your computer, you need three pieces: a GGUF model file, Ollama serving a local OpenAI-compatible API, and Pi wired up as the harness so the model can edit files and run shell commands. Everything stays on your machine.

Read every line of [setup.sh](setup.sh) before running it so you can verify I am not doing anything naughty on your computer. I kept it in plain bash instead of hiding anything behind a binary, and `--dry-run` prints every command and file write without changing your disk.

## Run the script

Clone or download this repository, read [setup.sh](setup.sh), and preview the whole run first:

```bash
chmod +x setup.sh
./setup.sh --dry-run
```

When you are ready to install and configure everything:

```bash
./setup.sh
```

You can also pass flags to skip the interactive prompt or pick a model directly:

```bash
./setup.sh --yes                 # accept the model recommended for your memory
./setup.sh --model qwen4         # install Qwen4-35B-A3B
./setup.sh --model inkling2      # install Inkling-2-Mini
```

## How the model picker works

The script verifies macOS, then reads your Apple Silicon chip and unified memory via `sysctl`.

If your Mac has 64 GB or more of unified memory, it defaults to `Qwen4-35B-A3B` (`hf.co/unsloth/Qwen4-35B-A3B-GGUF:UD-Q4_K_M`, 35.2 GB). You get a real step up in coding and agent capability while still leaving room for the KV cache. (macOS lets the GPU use roughly 2/3 to 3/4 of unified memory, so a 35.2 GB file does not fit on a 32 GB Mac.)

Below 64 GB, it defaults to `Inkling-2-Mini` and picks the quantization that fits your memory:

| Unified memory | Quantization | File size |
| --- | --- | --- |
| 48 GB or more | `UD-Q8_K_XL` | 22.9 GB |
| 32-47 GB | `UD-Q4_K_XL` | 17.6 GB |
| 20-31 GB | `UD-Q3_K_XL` | 13.6 GB |
| 14-19 GB | `UD-Q2_K_XL` | 9.1 GB |
| under 14 GB | `UD-IQ1_S` (with a warning: expect swapping) | 7.8 GB |

Pass `--quant <tag>` to pull a different Inkling-2-Mini quantization, for example `./setup.sh --model inkling2 --quant UD-Q4_K_M`.

Either way, the prompt shows `[1]` and `[2]` so you can press Enter for the default or override it.

## What `setup.sh` installs and edits

1. Installs Homebrew if `brew` is missing.
2. Installs the Hugging Face CLI (`hf`) and `ollama` via Homebrew if either is missing.
3. Installs `pi` from `https://pi.dev/install.sh` if `pi` is missing.
4. Starts `ollama serve` in the background if port `11434` is not already listening.
5. Pulls your chosen model with `ollama pull`.
6. Backs up `~/.pi/agent/models.json` with a timestamp if it already exists, then writes a stock `~/.pi/agent/models.json` pointed at `http://localhost:11434/v1` (`api: "openai-completions"`, `apiKey: "ollama"`).
7. Runs a small `curl` check against `http://localhost:11434/v1/chat/completions` to confirm local inference responds before exiting.

## Manual setup and Hugging Face sizing

If you want to configure Pi yourself or keep both models available, [pi-models.json](pi-models.json) is a stock template for `~/.pi/agent/models.json` that includes both `Qwen4-35B-A3B` and `Inkling-2-Mini`.

To size other models without doing memory math in your head, create a free Hugging Face account, open Settings and then Hardware, and add your Mac chip and memory. Hardware compatibility checks work on GGUF pages like Unsloth's, not raw Safetensors repos, and show green checkmarks next to quantizations likely to fit on your machine. Tighter quantizations fit smaller memory budgets and run faster, though you give up some accuracy compared to files closer to the raw weights. If you also want to download GGUFs straight from Hugging Face outside Ollama, run `hf auth login` once `hf` is installed.

## Test it in Pi

Open any folder you want to work in and start Pi:

```bash
pi
```

Run `/model` inside Pi (singular `/model`, even though the video says `/models`) and select your local model under `ollama`. Ask it for something concrete on your machine, such as the top three processes chewing through system resources right now. It runs locally, it is fast, and your data never leaves the computer.

## Next steps once you have it working

Pi is the starting harness I recommend because it stays simple enough that you can tell what the model is doing versus what the harness is adding. Once you spend time with it, try DeepSeek Harness or Hermes Agent on the same tasks and see where each one helps or gets in your way.

The same idea applies to Ollama. Ollama works across almost every machine out of the box, which makes it the right place to start, and also means it leaves speed on the table. Once you settle on one model and one Mac you plan to stick with, a custom inference engine built for that specific model and hardware combination can run much faster.

Take the red pouch.

Dr. Josh C. Simmons
