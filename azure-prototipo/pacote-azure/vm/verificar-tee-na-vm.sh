#!/usr/bin/env bash
# Roda DENTRO da VM. Mostra a CPU e se o TEE (TDX, SEV-SNP ou SGX) está ativo.
# Uso direto na VM: sudo bash verificar-tee-na-vm.sh
# (o ./06-verificar-tee.sh roda este arquivo remotamente via az vm run-command)

echo "== host: $(hostname)  |  kernel: $(uname -r)"
echo "== CPU"
lscpu | grep -E 'Model name|^CPU\(s\)|Hypervisor vendor|Flags' | sed 's/^Flags:.*/(flags omitidas)/'
grep -m1 -o -w -E 'tdx_guest|sev_snp|sev_es|sev|sgx' /proc/cpuinfo | sort -u | sed 's/^/flag TEE na CPU: /' || true
echo "== RAM: $(free -g | awk '/Mem:/{print $2}') GB"

echo "== Criptografia de memória (linha principal nas Confidential VMs do Azure)"
# journalctl -k -b não perde a linha quando o buffer do dmesg gira; no SNP do Azure aparece "AMD SEV" (+ "SEV: Status: vTom").
( journalctl -k -b --no-pager 2>/dev/null; dmesg 2>/dev/null ) | grep -m1 -i 'Memory Encryption Features active' \
  || echo "nenhuma (esperado nas VMs comuns e na SGX)"
echo "systemd-detect-virt --cvm: $(systemd-detect-virt --cvm 2>/dev/null || echo none)"
echo "Obs.: no Azure há um paravisor; /dev/tdx_guest e /dev/sev-guest podem não aparecer,"
echo "      e a atestação passa pelo vTPM. A linha acima é a que confirma o TEE."

echo "== TDX"
if dmesg 2>/dev/null | grep -qi 'tdx'; then
  dmesg | grep -i 'tdx' | head -5
  [[ -e /dev/tdx_guest ]] && echo "OK: /dev/tdx_guest existe (quote TDX disponível)"
else
  echo "não detectado"
fi

echo "== SEV-SNP"
if dmesg 2>/dev/null | grep -qi 'SEV'; then
  dmesg | grep -i 'SEV' | head -5
  [[ -e /dev/sev-guest ]] && echo "OK: /dev/sev-guest existe (report SNP disponível)"
else
  echo "não detectado"
fi

echo "== SGX"
if [[ -e /dev/sgx_enclave ]]; then
  echo "OK: /dev/sgx_enclave existe"; ls -l /dev/sgx_enclave /dev/sgx_provision 2>/dev/null
else
  echo "não detectado"
fi

echo "== vTPM (usado na atestação das Confidential VMs do Azure)"
ls /dev/tpm* 2>/dev/null || echo "sem /dev/tpm*"
