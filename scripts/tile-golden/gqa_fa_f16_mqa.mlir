cuda_tile.module @m {
  entry @gqa_fa_f16_mqa(%arg0: tile<ptr<f16>>, %arg1: tile<ptr<f16>>, %arg2: tile<ptr<f16>>, %arg3: tile<ptr<f16>>, %arg4: tile<f32>, %arg5: tile<i32>) {
    %0 = make_token : token
    %1 = assume div_by<16>, %arg0 : tile<ptr<f16>>
    %2 = make_tensor_view %1, shape = [16, 64, 128], strides = [8192, 128, 1] : tensor_view<16x64x128xf16, strides=[8192, 128, 1]>
    %3 = make_partition_view %2 : partition_view<tile=(1x64x128), padding_value = zero, tensor_view<16x64x128xf16, strides=[8192, 128, 1]>, dim_map=[0, 1, 2]>
    %4, %5, %6 = get_tile_block_id : tile<i32>
    %7, %8, %9 = get_tile_block_id : tile<i32>
    %10, %11, %12 = get_tile_block_id : tile<i32>
    %13, %14 = load_view_tko weak %3[%6, %7, %11] token=%0 : partition_view<tile=(1x64x128), padding_value = zero, tensor_view<16x64x128xf16, strides=[8192, 128, 1]>, dim_map=[0, 1, 2]>, tile<i32> -> tile<1x64x128xf16>, token
    %15 = reshape %13 : tile<1x64x128xf16> -> tile<64x128xf16>
    %16 = constant <f32: 1.4426950216293335> : tile<f32>
    %17 = mulf %arg4, %16 rounding<nearest_even> : tile<f32>
    %18 = assume div_by<16>, %arg1 : tile<ptr<f16>>
    %19 = make_tensor_view %18, shape = [2, %arg5, 128], strides = [16768, 128, 1] : tile<i32> -> tensor_view<2x?x128xf16, strides=[16768, 128, 1]>
    %20 = make_partition_view %19 : partition_view<tile=(1x64x128), padding_value = zero, tensor_view<2x?x128xf16, strides=[16768, 128, 1]>, dim_map=[0, 1, 2]>
    %21 = assume div_by<16>, %arg2 : tile<ptr<f16>>
    %22 = make_tensor_view %21, shape = [2, %arg5, 128], strides = [16768, 128, 1] : tile<i32> -> tensor_view<2x?x128xf16, strides=[16768, 128, 1]>
    %23 = make_partition_view %22 : partition_view<tile=(1x64x128), padding_value = zero, tensor_view<2x?x128xf16, strides=[16768, 128, 1]>, dim_map=[0, 1, 2]>
    %24, %25, %26 = get_index_space_shape %20 : partition_view<tile=(1x64x128), padding_value = zero, tensor_view<2x?x128xf16, strides=[16768, 128, 1]>, dim_map=[0, 1, 2]> -> tile<i32>
    %27 = constant <i32: 1> : tile<i32>
    %28 = subi %arg5, %27 : tile<i32>
    %29 = constant <f32: -Infinity> : tile<64x1xf32>
    %30 = constant <f32: 0.0> : tile<64x1xf32>
    %31 = constant <f32: 0.0> : tile<64x128xf32>
    %32 = constant <i32: 0> : tile<i32>
    %33 = constant <i32: 1> : tile<i32>
    %34, %35, %36 = for %37 in (%32 to %25, step %33) : tile<i32> iter_values(%38 = %29, %39 = %30, %40 = %31) -> (tile<64x1xf32>, tile<64x1xf32>, tile<64x128xf32>) {
      %41 = constant <i32: 8> : tile<i32>
      %42 = divi %6, %41 signed : tile<i32>
      %43, %44 = load_view_tko weak %20[%42, %37, %11] token=%0 : partition_view<tile=(1x64x128), padding_value = zero, tensor_view<2x?x128xf16, strides=[16768, 128, 1]>, dim_map=[0, 1, 2]>, tile<i32> -> tile<1x64x128xf16>, token
      %45 = reshape %43 : tile<1x64x128xf16> -> tile<64x128xf16>
      %46 = permute %45 [1, 0] : tile<64x128xf16> -> tile<128x64xf16>
      %47 = constant <f32: 0.0> : tile<64x64xf32>
      %48 = mmaf %15, %46, %47 : tile<64x128xf16>, tile<128x64xf16>, tile<64x64xf32>
      %49 = reshape %17 : tile<f32> -> tile<1x1xf32>
      %50 = broadcast %49 : tile<1x1xf32> -> tile<64x64xf32>
      %51 = mulf %48, %50 rounding<nearest_even> : tile<64x64xf32>
      %52 = constant <i32: 64> : tile<i32>
      %53 = muli %37, %52 : tile<i32>
      %54 = reshape %53 : tile<i32> -> tile<1x1xi32>
      %55 = broadcast %54 : tile<1x1xi32> -> tile<64x64xi32>
      %56 = iota : tile<64xi32>
      %57 = reshape %56 : tile<64xi32> -> tile<64x1xi32>
      %58 = broadcast %57 : tile<64x1xi32> -> tile<64x64xi32>
      %59 = constant <i32: 0> : tile<64x64xi32>
      %60 = muli %58, %59 : tile<64x64xi32>
      %61 = addi %55, %60 : tile<64x64xi32>
      %62 = iota : tile<64xi32>
      %63 = reshape %62 : tile<64xi32> -> tile<1x64xi32>
      %64 = broadcast %63 : tile<1x64xi32> -> tile<64x64xi32>
      %65 = addi %61, %64 : tile<64x64xi32>
      %66 = reshape %28 : tile<i32> -> tile<1x1xi32>
      %67 = broadcast %66 : tile<1x1xi32> -> tile<64x64xi32>
      %68 = cmpi less_than_or_equal %65, %67, signed : tile<64x64xi32> -> tile<64x64xi1>
      %69 = constant <f32: -Infinity> : tile<64x64xf32>
      %70 = select %68, %51, %69 : tile<64x64xi1>, tile<64x64xf32>
      %71 = reduce %70 dim=1 identities=[-Infinity : f32] : tile<64x64xf32> -> tile<64xf32> (%72: tile<f32>, %73: tile<f32>) {
        %74 = maxf %72, %73 : tile<f32>
        yield %74 : tile<f32>
      }
      %75 = reshape %71 : tile<64xf32> -> tile<64x1xf32>
      %76 = maxf %38, %75 : tile<64x1xf32>
      %77 = broadcast %76 : tile<64x1xf32> -> tile<64x64xf32>
      %78 = subf %70, %77 rounding<nearest_even> : tile<64x64xf32>
      %79 = exp2 %78 flush_to_zero : tile<64x64xf32>
      %80 = subf %38, %76 rounding<nearest_even> : tile<64x1xf32>
      %81 = exp2 %80 flush_to_zero : tile<64x1xf32>
      %82 = reduce %79 dim=1 identities=[0.0 : f32] : tile<64x64xf32> -> tile<64xf32> (%83: tile<f32>, %84: tile<f32>) {
        %85 = addf %83, %84 rounding<nearest_even> : tile<f32>
        yield %85 : tile<f32>
      }
      %86 = reshape %82 : tile<64xf32> -> tile<64x1xf32>
      %87 = mulf %39, %81 rounding<nearest_even> : tile<64x1xf32>
      %88 = addf %87, %86 rounding<nearest_even> : tile<64x1xf32>
      %89 = constant <i32: 8> : tile<i32>
      %90 = divi %6, %89 signed : tile<i32>
      %91, %92 = load_view_tko weak %23[%90, %37, %11] token=%0 : partition_view<tile=(1x64x128), padding_value = zero, tensor_view<2x?x128xf16, strides=[16768, 128, 1]>, dim_map=[0, 1, 2]>, tile<i32> -> tile<1x64x128xf16>, token
      %93 = reshape %91 : tile<1x64x128xf16> -> tile<64x128xf16>
      %94 = ftof %79 rounding<nearest_even> : tile<64x64xf32> -> tile<64x64xf16>
      %95 = broadcast %81 : tile<64x1xf32> -> tile<64x128xf32>
      %96 = mulf %40, %95 rounding<nearest_even> : tile<64x128xf32>
      %97 = mmaf %94, %93, %96 : tile<64x64xf16>, tile<64x128xf16>, tile<64x128xf32>
      continue %76, %88, %97 : tile<64x1xf32>, tile<64x1xf32>, tile<64x128xf32>
    }
    %98 = broadcast %35 : tile<64x1xf32> -> tile<64x128xf32>
    %99 = divf %36, %98 rounding<approx> flush_to_zero : tile<64x128xf32>
    %100 = ftof %99 rounding<nearest_even> : tile<64x128xf32> -> tile<64x128xf16>
    %101 = reshape %100 : tile<64x128xf16> -> tile<1x64x128xf16>
    %102 = assume div_by<16>, %arg3 : tile<ptr<f16>>
    %103 = make_tensor_view %102, shape = [16, 64, 128], strides = [8192, 128, 1] : tensor_view<16x64x128xf16, strides=[8192, 128, 1]>
    %104 = make_partition_view %103 : partition_view<tile=(1x64x128), padding_value = zero, tensor_view<16x64x128xf16, strides=[8192, 128, 1]>, dim_map=[0, 1, 2]>
    %105 = store_view_tko weak %101, %104[%6, %7, %11] token=%0 : tile<1x64x128xf16>, partition_view<tile=(1x64x128), padding_value = zero, tensor_view<16x64x128xf16, strides=[8192, 128, 1]>, dim_map=[0, 1, 2]>, tile<i32> -> token
    return
  }
}
