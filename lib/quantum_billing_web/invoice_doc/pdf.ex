defmodule QuantumBillingWeb.InvoiceDoc.PDF do
  @moduledoc """
  Turns an invoice's HTML document into a PDF with headless Chromium.

  The browser comes from `PDF_CHROME_PATH`, then `:pdf_chrome_path` config,
  then `PATH`; without one `render/2` returns `{:error, :no_renderer}`.
  Chromium's sandbox is disabled, which is safe only because it renders our own
  template with scripts and network turned off.
  """

  require Logger

  @candidates ~w(chromium chromium-browser google-chrome google-chrome-stable chrome)

  @doc """
  Renders `html` to a PDF binary.

 fix/public-pdf-busy
  Returns `{:ok, pdf}` or `{:error, reason}`: `:no_renderer`, `:timeout`,
  `:timeout_unavailable`, or `{:exit, status, output}`. Option: `:timeout` in ms (default 20,000).

  Returns `{:ok, pdf}` or `{:error, reason}` for setup, renderer or output failures.
  Option: `:timeout` in ms (default 20,000).

  """
  def render(html, opts \\ []) when is_binary(html) do
    case executable() do
      nil ->
        {:error, :no_renderer}

      binary ->
        timeout = Keyword.get(opts, :timeout, 20_000)

        directory =
          Path.join(System.tmp_dir!(), "qb-pdf-#{System.unique_integer([:positive])}")

        with :ok <- File.mkdir_p(directory) do
          try do
            source = Path.join(directory, "invoice.html")
            output = Path.join(directory, "invoice.pdf")

            with :ok <- File.write(source, html),
                 :ok <- run(binary, source, output, directory, timeout) do
              read_output(output)
            end
          after
            File.rm_rf(directory)
          end
        end
    end
  end

  @doc """
  The browser to use, or `nil`. Looked up per call, since releases run elsewhere than they build.
  """
  def executable do
    configured =
      System.get_env("PDF_CHROME_PATH") ||
        Application.get_env(:quantum_billing, :pdf_chrome_path)

    cond do
      is_binary(configured) and configured != "" and File.exists?(configured) -> configured
      is_binary(configured) and configured != "" -> nil
      true -> Enum.find_value(@candidates, &System.find_executable/1)
    end
  end

  defp run(binary, source, output, directory, timeout) do
    arguments = [
      "--headless=new",
      "--disable-gpu",
      # See the moduledoc: the input is our own file, not a page a user chose.
      "--no-sandbox",
      "--disable-dev-shm-usage",
      "--disable-extensions",
      "--disable-background-networking",
      "--no-first-run",
      "--no-default-browser-check",
      "--virtual-time-budget=5000",
      "--user-data-dir=#{Path.join(directory, "profile")}",
      "--no-pdf-header-footer",
      "--print-to-pdf-no-header",
      "--print-to-pdf=#{output}",
      "file://" <> source
    ]

 fix/public-pdf-busy
    timeout_binary =
      System.find_executable("timeout") || System.find_executable("gtimeout")

    task = Task.async(fn -> launch(binary, arguments) end)


    if is_nil(timeout_binary) do
      {:error, :timeout_unavailable}
    else
      duration = :erlang.float_to_binary(timeout / 1000, decimals: 3) <> "s"
 fix/public-pdf-busy
      {command_output, status} =
        System.cmd(
          timeout_binary,
          ["--signal=TERM", "--kill-after=1s", duration, binary | arguments],
          stderr_to_stdout: true
        )

      {:ok, {:error, reason}} ->
        {:error, {:launch_failed, reason}}

      {:ok, {output, status}} ->
        {:error, {:exit, status, String.slice(output, 0, 500)}}


      case status do
        0 ->
          :ok

        status when status in [124, 137] ->
          Logger.error("[PDF] #{binary} did not finish within #{timeout}ms")
          {:error, :timeout}

        status ->
          {:error, {:exit, status, String.slice(command_output, 0, 500)}}
      end
    end
  end

  defp launch(binary, arguments) do
    System.cmd(binary, arguments, stderr_to_stdout: true)
  rescue
    error in ErlangError -> {:error, error.original}
  end

  defp read_output(path) do
    case File.read(path) do
      # Catches a browser that exits zero without writing a PDF.
      {:ok, <<"%PDF-", _rest::binary>> = pdf} -> {:ok, pdf}
      {:ok, _not_a_pdf} -> {:error, :not_a_pdf}
      {:error, reason} -> {:error, {:unreadable, reason}}
    end
  end
end
