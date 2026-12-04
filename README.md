# cloud-ai-lab

Automation for running a transient/temporary set of models with the purpose of
running a AI security training lab.  The focus is to use real tools, real models, and
demonstrate both effectiveness and how such attacks hide and play out in realistic
scenarios.  The environment is designed to be built from scratch every time to 
ensure past and future students and experiments cannot survive the lab, or be 
able to affect eachother.

Such setup is tedious to repeat, so this small framework was created to automate them, 
and build future attack/threat scenarios into. 

## Content
This repo makes use of the following toolsets

- [Ollama](https://ollama.com/) (on [Github](https://github.com/ollama/ollama))
- [LiteLLM](https://www.litellm.ai/) (on [Github](https://github.com/BerriAI/litellm))
- [Open WebUI](https://openwebui.com/) (on [Github](https://github.com/open-webui/open-webui))

In this project, these tools are used to provide a deliberately vulnerable LLM agent scenario to a constrained set of users.  The repo and setup script are meant for building using

- a cloud instance in [RunPod](https://www.runpod.io/),
- testing using local containers.  

> [!CAUTION]
> **Training use only.** Some of what is provided here is deliberately
> hostile or unrestricted.  One scenario makes the model corrupt outputs, and
> another attempts to obtain the users' password.  Tell participants, never
> enter real credentials, and do not expose the lab to people who have not
> agreed to take part.

## Requirements

**Using Runpod:** 
- Runpod account and Runpod API key.
- OpenSSH client.

**Running Locally:**
- Podman, (docker would absolutely work, although I haven't adjusted or tested for docker yet).
- Python 3.12 or later, 
- OpenSSH client. 

> [!WARNING]
> The first run downloads all configured models and will download several gigabytes.

## Use

```bash
# Copy initial configuration file and change settings
cp .env.example .env

# Run the lab - build the container and set everything up
./lab apply --local

# Configure admin and participant logins
./lab creds --local
```

| Command | Does |
|---|---|
| `./lab apply --local` | Create if needed, copy files over SSH, run setup. Safe to repeat |
| `./lab apply --local --reset` | Also drop the LiteLLM database and Open WebUI data |
| `./lab apply --local --rebuild` | Start from a fresh container, keeping models and data |
| `./lab status --local` | Service states |
| `./lab watch --local` | tmux view of all logs (detach with `Ctrl+b d`) |
| `./lab logs litellm -f --local` | Follow one log |
| `./lab logs --save --local` | Copy all logs to `out/local/logs/` |
| `./lab restart litellm --local` | Restart one service |
| `./lab ssh --local` | Shell in the container |
| `./lab down --local [--wipe]` | Remove the container, and with `--wipe` its data |

Open WebUI is on <http://localhost:44124>, the LiteLLM UI on
<http://localhost:44123/ui> and the demo agent on <http://localhost:8501>.
All ports are bound to your machine only.

## Seeing what was configured

After each `apply`, the configuration generated on the target is copied to
`out/local/rendered/`: LiteLLM config and hooks, supervisor config and
Modelfiles. To try a change, edit the files in `pod/` and run `apply` again.

## Settings

`.env.example` documents every setting. `.env` overrides it and is ignored by
git. Only the settings listed in `lab` are sent to the target. Blank secrets are
generated there and kept between runs.

The local container runs small CPU models (`LOCAL_MODEL_*`) under the same names
as the full ones. Their answers say little about how the real models behave, and
the small guard model may judge differently.

## Layout

| Path | Contents |
|---|---|
| `lab` | Command run on your machine |
| `pod/` | Everything copied to the target |
| `local/` | Container that stands in for a fresh pod |
| `out/` | Copied configs, logs and SSH key (ignored by git) |
