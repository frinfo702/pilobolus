"""Runs a Jupyter kernel for the notebook plugin: JSON lines in, JSON lines out."""
import sys

# Started with -c in the notebook's folder: a queue.py there would replace the standard one.
# (-I would also hide packages installed with pip --user.)
if sys.path and sys.path[0] == "":
    del sys.path[0]

import base64, contextlib, io, json, os, queue, signal, subprocess, tempfile, threading, time

# The plugin starts it as `python3 -u -c LAUNCHER <this file> <kernel> <root> <path>`, so that
# it can run itself again under another interpreter (`main`).
LAUNCHER = "import sys; exec(sys.argv[1])"
REEXEC = "PILOBOLUS_NOTEBOOK_REEXEC"
if sys.argv[0] == "-c":
    SOURCE, ARGS = sys.argv[1], sys.argv[2:]
else:
    with open(__file__, encoding="utf-8") as f:
        SOURCE, ARGS = f.read(), sys.argv[1:]

# A cell's output is resent whole, so it is kept small enough for one message.
MAX_TEXT = 200_000
MAX_IMAGES = 2_000_000
# The host drops a line over 3 MiB, and with it the message's `done`; escaping makes
# non-ASCII text up to 12 times longer than MAX_TEXT counts it.
MAX_LINE = 3_000_000
TOO_LARGE = {"name": "stderr", "output_type": "stream", "text": ["[output too large, dropped]\n"]}
# The main thread and the stdin reader both send; large pipe writes can interleave.
send_lock = threading.Lock()


def send(**message):
    line = json.dumps(message)
    if len(line) > MAX_LINE:
        # ponytail: drops the whole output; trimming each stream to fit would keep its end.
        line = json.dumps(message | {"outputs": [TOO_LARGE]})
    with send_lock:
        sys.stdout.write(line + "\n")
        sys.stdout.flush()


class Kernel:
    def __init__(self, name="python3", missing=None):
        self.name, self.manager, self.client = name, None, None
        # The kernel the notebook names when it is not installed, until the status says so.
        self.missing = missing

    def start(self):
        if self.manager:
            return
        from jupyter_client import KernelManager
        from jupyter_client.kernelspec import KernelSpecManager

        # `python3` is this interpreter: an installed spec of that name may run another one.
        specs = {"kernel_spec_manager": KernelSpecManager(kernel_dirs=[])} if self.name == "python3" else {}
        manager = KernelManager(kernel_name=self.name, **specs)
        manager.start_kernel(stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        client = manager.client()
        try:
            client.start_channels()
            client.wait_for_ready(timeout=30)
        except BaseException:
            # Unset, stop() could not reach it, and each retry would leave one more running.
            try:
                client.stop_channels()
            finally:
                manager.shutdown_kernel(now=True)
            raise
        self.manager, self.client = manager, client

    def stop(self):
        manager, client = self.manager, self.client
        self.manager = self.client = None
        if manager:
            try:
                client.stop_channels()
                manager.shutdown_kernel(now=True)
            except Exception:  # a dead kernel has nothing left to stop
                pass


def as_saved(outputs):
    """`outputs` as Jupyter writes them to a file: text as lines, keys sorted."""
    def lines(value):
        return value.splitlines(True) if isinstance(value, str) else value

    saved = []
    for output in outputs:
        output = dict(output)
        if "text" in output:
            output["text"] = lines(output["text"])
        if "data" in output:
            output["data"] = {
                mime: lines(value) if mime.startswith(("text/", "image/")) else value
                for mime, value in sorted(output["data"].items())
            }
        saved.append(dict(sorted(output.items())))
    return saved


def size(outputs):
    text = images = 0
    for output in outputs:
        text += len(output.get("text", ""))
        for mime, value in output.get("data", {}).items():
            if mime.startswith("image/"):
                images += len(value)
            else:
                text += len(str(value))
    return text, images


def add(outputs, kind, content):
    """Appends an iopub message to a cell's nbformat outputs."""
    if kind == "stream":
        if outputs and outputs[-1].get("name") == content["name"]:
            outputs[-1]["text"] = (outputs[-1]["text"] + content["text"])[-MAX_TEXT:]
            return
        output = {"name": content["name"], "output_type": "stream", "text": content["text"][-MAX_TEXT:]}
    elif kind == "error":
        output = {k: content[k] for k in ("ename", "evalue", "traceback")} | {"output_type": "error"}
    else:
        data = dict(content["data"])
        if len(data.get("text/html", "")) > MAX_TEXT:
            del data["text/html"]
        output = {"data": data, "metadata": content.get("metadata", {}), "output_type": kind}
        if kind == "execute_result":
            output["execution_count"] = content["execution_count"]
    text, images = size(outputs + [output])
    if text > 2 * MAX_TEXT or images > MAX_IMAGES:
        output = {"name": "stderr", "output_type": "stream", "text": "[output too large, dropped]\n"}
        if outputs and outputs[-1] == output:
            return
    outputs.append(output)


def short(name):
    """The kernel as the status line keeps it: the spec, or this Python's environment."""
    if name != "python3":
        return name
    version = "%d.%d" % sys.version_info[:2]
    return f"{os.path.basename(sys.prefix)} ({version})" if sys.prefix != sys.base_prefix else f"python {version}"


def started(kernel):
    """The status when `kernel` has started."""
    label = sys.executable if kernel.name == "python3" else kernel.name
    # The notebook's kernel is not installed: said once, as the cells run in Python instead.
    if kernel.missing:
        label += f" ({kernel.missing} is not installed)"
        kernel.missing = None
    return f"kernel: {label}"


def execute(kernel, request, pending):
    """Whether the cell failed; None when the bridge is to quit."""
    outputs, count, clear, failed = [], None, False, False
    if not kernel.manager:
        try:
            kernel.start()
        except BaseException:
            # The statusline would name a kernel that is not running.
            send(kernel=None)
            raise
        send(view_id=request.get("view_id"), status=started(kernel), kernel=short(kernel.name))
    msg_id = kernel.client.execute(request["code"], allow_stdin=False)
    dirty, sent = False, 0.0
    while True:
        # Interrupt and quit act on the running cell; executions wait their turn.
        while not pending.control.empty():
            if pending.control.get() == "interrupt":
                kernel.manager.interrupt_kernel()
            else:
                return None
        try:
            message = kernel.client.get_iopub_msg(timeout=0.1)
        except queue.Empty:
            message = None
            if not kernel.manager.is_alive():
                # The next run starts a new one.
                kernel.stop()
                send(kernel=None)
                raise RuntimeError("the kernel died")
        if message and message["parent_header"].get("msg_id") == msg_id:
            kind, content = message["msg_type"], message["content"]
            if kind == "execute_input":
                count = content["execution_count"]
            elif kind == "clear_output":
                clear = True
                if not content.get("wait"):
                    outputs, clear, dirty = [], False, True
            elif kind in ("stream", "error", "display_data", "execute_result"):
                if clear:
                    outputs, clear = [], False
                # Known here: `add` may drop the error when the output is too large.
                failed = failed or kind == "error"
                add(outputs, kind, content)
                dirty = True
            elif kind == "status" and content["execution_state"] == "idle":
                break
        if dirty and time.monotonic() - sent > 0.1:
            send(id=request["id"], count=count, outputs=as_saved(outputs), done=False)
            dirty, sent = False, time.monotonic()
    send(id=request["id"], count=count, outputs=as_saved(outputs), done=True)
    return failed


def open_image(request):
    with tempfile.NamedTemporaryFile(suffix="." + request["kind"], delete=False) as f:
        f.write(base64.b64decode(request["base64"]))
    command = "open" if sys.platform == "darwin" else "xdg-open"
    subprocess.Popen([command, f.name], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


class Pending:
    def __init__(self):
        self.work, self.control = queue.Queue(), queue.Queue()

    def read(self):
        for line in sys.stdin:
            request = json.loads(line)
            if request["op"] == "interrupt":
                self.control.put("interrupt")
                # Jupyter stops the queue on an interrupt.
                # get_nowait: the main thread may take the last one first.
                while True:
                    try:
                        dropped = self.work.get_nowait()
                    except queue.Empty:
                        break
                    send(id=dropped.get("id"), count=None, outputs=[], done=True)
            elif request["op"] == "open":
                # Raising here would end this thread, and with it every later run and interrupt.
                try:
                    open_image(request)
                except Exception as error:
                    send(view_id=request.get("view_id"), status=f"cannot open the image: {error}")
            else:
                self.work.put(request)
        self.control.put("quit")
        self.work.put(None)


def find_venv(start, root):
    """The python of the nearest `.venv` from `start` up to `root`, or None."""
    d = os.path.abspath(start)
    root = os.path.abspath(root) if root else d
    while True:
        for parts in (("bin", "python"), ("Scripts", "python.exe")):
            python = os.path.join(d, ".venv", *parts)
            if os.path.isfile(python):
                return python
        if d == root or os.path.commonpath([d, root]) != root:
            return None
        d = os.path.dirname(d)


def resolve(choice, root, path):
    """("python", interpreter, missing) or ("spec", kernel spec name, None): the one chosen,
    else the notebook's kernelspec, else the nearest `.venv`, else this interpreter. `missing`
    is the kernel the notebook names when it is not installed."""
    if choice:
        return ("python" if os.path.isabs(choice) else "spec"), choice, None
    missing = None
    if path.lower().endswith(".ipynb"):
        try:
            with open(path, encoding="utf-8") as f:
                name = json.load(f)["metadata"]["kernelspec"]["name"]
        except Exception:  # no metadata: as if unnamed
            name = "python3"
        # `python3` names whatever Python is at hand.
        if isinstance(name, str) and name != "python3":
            try:
                from jupyter_client.kernelspec import KernelSpecManager
                KernelSpecManager().get_kernel_spec(name)
                return "spec", name, None
            except Exception:  # no such spec, no jupyter_client
                missing = name
    return "python", find_venv(os.getcwd(), root) or sys.executable, missing


def list_kernels(root=""):
    """`--list`: the kernels to choose from, as picker items."""
    python = {"name": "python3", "display_name": "Python 3", "language": "python"}
    items = []

    def item(kernel, label, detail, spec):
        items.append({"id": json.dumps({"kernel": kernel, "kernelspec": spec}), "label": label, "detail": detail})

    venv = find_venv(os.getcwd(), root)
    if venv:
        item(venv, ".venv", venv, python | {"display_name": "Python 3 (.venv)"})
    item(sys.executable, "python3", sys.executable, python)
    try:
        from jupyter_client.kernelspec import KernelSpecManager
        specs = KernelSpecManager().get_all_specs()
    except Exception:  # without jupyter_client, only the interpreters
        specs = {}
    for name, found in sorted(specs.items()):
        if name != "python3":
            # One kernel.json missing a field does not hide the kernels after it.
            spec = found.get("spec", {})
            label = spec.get("display_name") or name
            item(name, label, name, {"name": name, "display_name": label, "language": spec.get("language", "")})
    print(json.dumps(items))


def main(choice="", root="", path="", missing=""):
    # `missing`: the run again resolves the interpreter it was given, so it is told this.
    kind, name, unnamed = resolve(choice, root, path)
    missing = unnamed or missing or None
    # Set on the run again: there sys.executable can still differ from `name` (a .venv linked
    # elsewhere, a wrapper script), and comparing them again would run it again forever.
    again = os.environ.pop(REEXEC, None)
    if kind == "python" and not again and os.path.abspath(name) != os.path.abspath(sys.executable):
        try:
            # The `python3` kernel of that interpreter.
            os.execve(name, [name, "-u", "-c", LAUNCHER, SOURCE, name, root, path, missing or ""], os.environ | {REEXEC: "1"})
        except OSError:  # a broken .venv: this interpreter's kernel, which the status names
            pass
    # The editor ends the bridge this way: leave through `finally`, which stops the kernel.
    signal.signal(signal.SIGTERM, lambda *_: sys.exit())
    kernel, pending = Kernel("python3" if kind == "python" else name, missing), Pending()
    threading.Thread(target=pending.read, daemon=True).start()
    serve(kernel, pending)


def serve(kernel, pending):
    # As in JupyterLab, running all cells stops at one that fails.
    failed_batch = None
    try:
        while (request := pending.work.get()) is not None:
            while not pending.control.empty():
                if pending.control.get() == "quit":
                    return
            batch = request.get("batch")
            if batch and batch == failed_batch:
                send(id=request["id"], count=None, outputs=[], done=True)
                continue
            try:
                failed = execute(kernel, request, pending)
                if failed is None:
                    return
                if failed:
                    failed_batch = batch
            except Exception as error:  # reported under the cell
                failed_batch = batch
                # Without ipykernel, jupyter_client has no `python3` spec to start; another
                # kernel needs only jupyter_client, which is missing if the import failed.
                hint = ""
                if kernel.name == "python3" and (
                        isinstance(error, ImportError) or type(error).__name__ == "NoSuchKernel"):
                    hint = f" ({sys.executable} -m pip install ipykernel)"
                elif isinstance(error, ImportError):
                    hint = f" ({sys.executable} -m pip install jupyter_client)"
                send(id=request["id"], count=None, done=True, outputs=[{
                    "output_type": "error", "ename": type(error).__name__,
                    "evalue": f"{error}{hint}", "traceback": []}])
    finally:
        kernel.stop()


def check():
    """`python3 bridge.py --check`: a cell whose error was dropped for size still fails,
    its batch stops there, and the next batch runs."""
    global send
    sent = []
    send = lambda **m: sent.append(m)

    class Fake:
        """A kernel whose cells print too much; "fail" ones then raise."""
        def __init__(self):
            self.manager, self.client, self.iopub = self, self, []
        def start(self):
            pass
        stop = start
        def execute(self, code, allow_stdin):
            reply = lambda kind, **content: {"parent_header": {"msg_id": code}, "msg_type": kind, "content": content}
            self.iopub = [reply("stream", name=name, text="x" * MAX_TEXT) for name in ("stdout", "stderr", "stdout")]
            if code == "fail":
                self.iopub.append(reply("error", ename="E", evalue="", traceback=[]))
            self.iopub.append(reply("status", execution_state="idle"))
            return code
        def get_iopub_msg(self, timeout):
            return self.iopub.pop(0)

    pending = Pending()
    for id, code, batch in [(1, "ok", 9), (2, "fail", 9), (3, "ok", 9), (4, "ok", 10)]:
        pending.work.put({"op": "execute", "id": id, "code": code, "batch": batch})
    pending.work.put(None)
    serve(Fake(), pending)
    done = [m for m in sent if m["done"]]
    assert [m["id"] for m in done] == [1, 2, 3, 4], done
    assert all(o["output_type"] != "error" for o in done[1]["outputs"])  # dropped
    assert done[2]["outputs"] == [] and done[3]["outputs"], done  # 3 skipped, 4 ran

    # A .venv whose Python reports another sys.executable is run once, not again and again.
    if os.name == "posix":
        with tempfile.TemporaryDirectory() as root:
            python = os.path.join(root, ".venv", "bin", "python")
            os.makedirs(os.path.dirname(python))
            with open(python, "w") as f:
                f.write(f'#!/bin/sh\necho run >&2\nexec "{sys.executable}" "$@"\n')
            os.chmod(python, 0o755)
            run = subprocess.run([sys.executable, "-u", "-c", LAUNCHER, SOURCE, "", root, ""], cwd=root,
                                 stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=10)
            assert run.returncode == 0 and run.stderr.count("run") == 1, run.stderr[:200]

            # A notebook naming a kernel that is not installed: the run again still says so.
            notebook = os.path.join(root, "a.ipynb")
            with open(notebook, "w") as f:
                json.dump({"metadata": {"kernelspec": {"name": "no-such-kernel"}}}, f)
            call = "\n    serve(kernel, pending)\n"
            assert SOURCE.count(call) == 1
            status = SOURCE.replace(call, "\n    print(started(kernel))\n")
            run = subprocess.run([sys.executable, "-u", "-c", LAUNCHER, status, "", root, notebook], cwd=root,
                                 stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=10)
            assert run.stderr.count("run") == 1, run.stderr[:200]
            assert run.stdout.endswith("(no-such-kernel is not installed)\n"), run.stdout[:200]

    # No image opener (a headless machine): said, and the reader goes on.
    def missing(*_, **__):
        raise FileNotFoundError("xdg-open")
    subprocess.Popen, sent[:] = missing, []
    sys.stdin = iter(['{"op": "open", "view_id": 7, "kind": "png", "base64": ""}\n', '{"op": "execute", "id": 5}\n'])
    pending = Pending()
    pending.read()
    assert sent[0]["view_id"] == 7 and "xdg-open" in sent[0]["status"], sent
    assert pending.work.get()["id"] == 5

    # jupyter_client without ipykernel: only `python3` is told how to install it.
    class NoSuchKernel(Exception):
        pass
    class Missing:
        manager = None
        def __init__(self, name):
            self.name = name
        def start(self):
            raise NoSuchKernel(self.name)
        def stop(self):
            pass
    for name, hinted in [("python3", True), ("julia", False)]:
        sent[:], pending = [], Pending()
        pending.work.put({"op": "execute", "id": 6, "code": "1"})
        pending.work.put(None)
        serve(Missing(name), pending)
        # The statusline is cleared, as no kernel runs.
        assert sent[0] == {"kernel": None}, sent
        assert ("pip install ipykernel" in sent[1]["outputs"][0]["evalue"]) == hinted, sent

    # A kernel that dies mid-cell clears the statusline too.
    class Dead:
        name, missing = "python3", None
        def __init__(self):
            self.manager = self.client = self
        def execute(self, code, allow_stdin):
            return code
        def get_iopub_msg(self, timeout):
            raise queue.Empty
        def is_alive(self):
            return False
        def stop(self):
            self.manager = None
    sent[:], pending = [], Pending()
    pending.work.put({"op": "execute", "id": 7, "code": "1"})
    pending.work.put(None)
    serve(Dead(), pending)
    assert sent[0] == {"kernel": None} and sent[1]["outputs"][0]["evalue"] == "the kernel died", sent

    # The nearest .venv up to the root, which a notebook's `python3` kernelspec leaves alone.
    with tempfile.TemporaryDirectory() as tmp:
        tmp = os.path.realpath(tmp)
        venv = os.path.join(tmp, ".venv", "bin", "python")
        sub = os.path.join(tmp, "sub")
        os.makedirs(os.path.dirname(venv))
        os.makedirs(sub)
        open(venv, "w").close()
        notebook = os.path.join(sub, "a.ipynb")
        with open(notebook, "w") as f:
            json.dump({"metadata": {"kernelspec": {"name": "python3"}}}, f)
        assert find_venv(sub, tmp) == venv
        assert find_venv(sub, sub) is None
        cwd = os.getcwd()
        os.chdir(sub)
        try:
            assert resolve("", tmp, notebook) == ("python", venv, None)
            assert resolve("/usr/bin/python3", tmp, notebook) == ("python", "/usr/bin/python3", None)
            assert resolve("ir", tmp, notebook) == ("spec", "ir", None)
            version = "%d.%d" % sys.version_info[:2]
            # In a virtual environment, as in `nix develop`'s Python, which has none.
            here = f"{os.path.basename(sys.prefix)} ({version})" if sys.prefix != sys.base_prefix else f"python {version}"
            assert short("ir") == "ir" and short("python3") == here, short("python3")
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                list_kernels(tmp)
            items = json.loads(out.getvalue())
            assert [json.loads(i["id"])["kernel"] for i in items[:2]] == [venv, sys.executable], items
            assert json.loads(items[0]["id"])["kernelspec"]["name"] == "python3", items
            # A notebook naming an installed kernel reopens in it, not in the .venv.
            with open(notebook, "w") as f:
                json.dump({"metadata": {"kernelspec": {"name": "ir"}}}, f)
            def get_kernel_spec(self, name):
                if name != "ir":
                    raise KeyError(name)
            fake = type(sys)("jupyter_client.kernelspec")
            fake.KernelSpecManager = type("KernelSpecManager", (), {"get_kernel_spec": get_kernel_spec})
            saved = {m: sys.modules.get(m) for m in ("jupyter_client", "jupyter_client.kernelspec")}
            sys.modules.update({"jupyter_client": type(sys)("jupyter_client"), "jupyter_client.kernelspec": fake})
            try:
                assert resolve("", tmp, notebook) == ("spec", "ir", None)
                upper = os.path.join(sub, "B.IPYNB")
                os.rename(notebook, upper)
                assert resolve("", tmp, upper) == ("spec", "ir", None)
                # One not installed runs in Python, and is named so the status can say it.
                with open(upper, "w") as f:
                    json.dump({"metadata": {"kernelspec": {"name": "julia"}}}, f)
                assert resolve("", tmp, upper) == ("python", venv, "julia")
            finally:
                for m, module in saved.items():
                    if module is None:
                        sys.modules.pop(m)
                    else:
                        sys.modules[m] = module
        finally:
            os.chdir(cwd)
    print("ok")


if __name__ == "__main__":
    if ARGS == ["--check"]:
        check()
    elif ARGS[:1] == ["--list"]:
        list_kernels(*ARGS[1:])
    else:
        main(*ARGS)
