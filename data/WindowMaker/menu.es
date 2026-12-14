//
// Definición del Menu de Aplicaciones para WindowMaker (en ESPAÑOL)
//
// La sintaxis es:
//
// <Título> <Comando> <Parámetros> , donde :
//
//
// <Título> cadena de texto usada como el título.Tiene que estar entre ""
//
// <Comando> un comando de los siguientes :
//	MENU - comienza la definición del (sub)menu.
//	END  - termina la definición del (sub)menu.
//	EXEC <programa> - ejecuta un programa externo
//	EXIT - sale del entorno gráfico
//	RESTART [<entorno gráfico>] - reinicializa WindowMaker o arranca otro entorno
//	REFRESH - refresca el escritorio
//	ARRANGE_ICONS - ordena los iconos del escritorio
//	SHUTDOWN - cierra todas las aplicaciones (y cierra la sesión de las X)
//	WORKSPACE_MENU - Añade un submenú para las operaciones del area de trabajo
//	SHOW_ALL - muestra todas las ventanas en el área de trabajo
//	HIDE_OTHERS - oculta toda las ventanas del area de trabajo,
//		excepto la que tiene el foco (o la ultima que haya recibido el foco)
//
// <Parametros> es el programa a ejecutar.
//
// ** Opciones para a linea de comando EXEC :
// %s - se sustituye por la corriente seleción. Si la selección no es posible ,
//      el comando es cancelado
// %w - se sustituye con la corrente ID de la ventana selecionada . Si no hay
//      ventanas selecionadas , no se devuolve nada.
//
// Se puede anular carácteres especiales (como % e ") con el caracter \ :
// ejemplo: xterm -T "\"Terminal X\""
//
// A cada estamento de MENU se debe de corresponder un estamento END al final
// Observa los ejemplos:

#include "wmmacros"

"Aplicaciones" MENU
	"Información" MENU
		"Acerca de WayStep" INFO_PANEL
		"Legal" LEGAL_PANEL
		"Lista de procesos" EXEC waystep-default terminal top
	"Información" END
	"Ejecutar..." SHEXEC %a(Ejecutar,Escriba la orden a ejecutar:)
	"Terminal" EXEC waystep-default terminal
	"Navegador web" EXEC waystep-default browser
	"Explorador de archivos" EXEC waystep-default files
	"Áreas de trabajo" WORKSPACE_MENU
	"Aplicaciones" XDG_MENU

	"Comandos" MENU
		"Esconder otras" HIDE_OTHERS
		"Mostrar todas" SHOW_ALL
		"Alinear iconos" ARRANGE_ICONS
		"Refrescar" REFRESH
		"Bloquear" EXEC waystep-lock
	"Comandos" END

	"Apariencia" OPEN_MENU "appearance.menu"

	"Sesión" MENU
		"Guardar sesión" SAVE_SESSION
		"Borrar sesión" CLEAR_SESSION
		"Reiniciar WayStep" RESTART
		"Salir" EXIT
	"Sesión" END
"Aplicaciones" END
