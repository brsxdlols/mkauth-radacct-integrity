# MK-Auth RADACCT Integrity — V2.1 beta

Bruno Fontes Network Consulting.

Ferramenta independente de diagnóstico, manutenção e monitoramento do índice UNIQUE de acctuniqueid em mkradius.radacct. Versão universal em homologação: não distribuir em massa antes de testar em ambiente controlado.

## Instalação

Como root, baixar a revisão fixa, verificar SHA256 e sintaxe antes de executar:

```bash
curl -fL https://raw.githubusercontent.com/brsxdlols/mkauth-radacct-integrity/a9fafaafc5300c58cb6fb6e0e7b30c309a4bd6ec/radacct-universal-v2.1.sh -o /root/radacct-universal-v2.1.sh &&
echo '6502362d6fc0aeb37d8ccec68dc8ed23f79cf5a54257f64df010751c137ec5fd  /root/radacct-universal-v2.1.sh' | sha256sum -c - &&
bash -n /root/radacct-universal-v2.1.sh &&
bash /root/radacct-universal-v2.1.sh &&
bf-radacct-fix
```

Menu: execução imediata ou agendamento único para as próximas 03h00 locais. Em outro SSH: `watch -n 1 bf-radacct-info`. Ctrl+C encerra o watch, não a manutenção.

## Segurança e limites

Backup prévio, verificações de recursos e compatibilidade, lotes de 500, tentativas limitadas em caso de bloqueio, validação do UNIQUE e retorno dos serviços. A limpeza mantém o maior radacctid por identificador, não consolida todos os dados dos registros removidos. Pode haver indisponibilidade de autenticação e painel. Estimativas não garantem duração. Não há rollback integral automático. Não executar em paralelo com outras manutenções. UNIQUE existente com inconsistências, triggers e outros cenários incompatíveis exigem análise especializada.

Monitor local a cada cinco minutos: verifica metadados do UNIQUE e alterações no up_database.sql, registra alertas; não impede remoção do índice nem reconstrói automaticamente. Não comprova integridade física do índice. O UNIQUE não impede sessões diferentes com identificadores diferentes.

## Homologação

Testar primeiro em cópia ou MK-Auth de pequeno porte, com backup recuperável. Validar antes/depois da atualização MK-Auth: índice, duplicidades, accounting, autenticação, serviços, cron e logs do monitor. A V8.3 específica teve sucesso em produção; isso não equivale à homologação desta versão universal. Não utilizar para reparo de índice inconsistente.
