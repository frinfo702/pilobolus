"""Runs a Jupyter kernel for the notebook plugin: JSON lines in, JSON lines out."""
import base64, json, queue, signal, subprocess, sys, tempfile, threading, time

# A cell's output is resent whole, so it is kept small enough for one message.
MAX_TEXT = 200_000
MAX_IMAGES = 2_000_000


def send(**message):
    sys.stdout.write(json.dumps(message) + "\n")
    sys.stdout.flush()


class Kernel:
    def __init__(self):
        self.manager = self.client = None

    def start(self):
        if self.manager:
            return
        from jupyter_client import KernelManager

        manager = KernelManager(kernel_name="python3")
        # The `python3` kernel spec means "this interpreter".
        manager.start_kernel(stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        client = manager.client()
        client.start_channels()
        client.wait_for_ready(timeout=30)
        self.manager, self.client = manager, client

    def stop(self):
        if self.manager:
            self.client.stop_channels()
            self.manager.shutdown_kernel(now=True)
            self.manager = self.client = None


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


def execute(kernel, request, pending):
    outputs, count, clear = [], None, False
    kernel.start()
    msg_id = kernel.client.execute(request["code"], allow_stdin=False)
    dirty, sent = False, 0.0
    while True:
        # Interrupt and quit act on the running cell; executions wait their turn.
        while not pending.control.empty():
            if pending.control.get() == "interrupt":
                kernel.manager.interrupt_kernel()
            else:
                return False
        try:
            message = kernel.client.get_iopub_msg(timeout=0.1)
        except queue.Empty:
            message = None
            if not kernel.manager.is_alive():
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
                add(outputs, kind, content)
                dirty = True
            elif kind == "status" and content["execution_state"] == "idle":
                break
        if dirty and time.monotonic() - sent > 0.1:
            send(id=request["id"], count=count, outputs=as_saved(outputs), done=False)
            dirty, sent = False, time.monotonic()
    send(id=request["id"], count=count, outputs=as_saved(outputs), done=True)
    return True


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
                while not self.work.empty():
                    dropped = self.work.get()
                    send(id=dropped.get("id"), count=None, outputs=[], done=True)
            elif request["op"] == "open":
                open_image(request)
            else:
                self.work.put(request)
        self.control.put("quit")
        self.work.put(None)


def main():
    # The editor ends the bridge this way: leave through `finally`, which stops the kernel.
    signal.signal(signal.SIGTERM, lambda *_: sys.exit())
    kernel, pending = Kernel(), Pending()
    threading.Thread(target=pending.read, daemon=True).start()
    try:
        while (request := pending.work.get()) is not None:
            while not pending.control.empty():
                if pending.control.get() == "quit":
                    return
            try:
                if not execute(kernel, request, pending):
                    return
            except Exception as error:  # reported under the cell
                hint = " (pip install jupyter_client ipykernel)" if isinstance(error, ImportError) else ""
                send(id=request["id"], count=None, done=True, outputs=[{
                    "output_type": "error", "ename": type(error).__name__,
                    "evalue": f"{error}{hint}", "traceback": []}])
    finally:
        kernel.stop()


main()
